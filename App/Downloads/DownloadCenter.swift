import SwiftUI
import UserNotifications
import FileManagerCore

/// Saves download records in order, off the main actor: JSON files for the public library,
/// sealed states inside the private one.
final class RecordWriter: @unchecked Sendable {
    private let root: URL
    private let vault: VaultStore
    private let queue = DispatchQueue(label: "downloads.records", qos: .utility)
    private let lock = NSLock()
    private var chains: [UUID: Task<Void, Never>] = [:]

    init(root: URL, vault: VaultStore) { self.root = root; self.vault = vault }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func save(_ record: DownloadRecord, privately: Bool) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        if privately {
            let vault = vault, id = record.id
            lock.withLock {
                let previous = chains[id]
                chains[id] = Task { await previous?.value; try? await vault.saveTransferState(id, data) }
            }
        } else {
            let folder = folder(record.id)
            queue.async {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? data.write(to: folder.appendingPathComponent("record.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }
    /// Waits for every pending write.
    func flush() async {
        let pending = lock.withLock { Array(chains.values) }
        for task in pending { await task.value }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
    }
    func discard(_ id: UUID, privately: Bool) async {
        if privately {
            let previous = lock.withLock { chains.removeValue(forKey: id) }
            await previous?.value
            await vault.discardTransfer(id)
        } else {
            let folder = folder(id)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                queue.async { try? FileManager.default.removeItem(at: folder); done.resume() }
            }
        }
    }
}

/// Every download of the app: the queue, the engines, where files go, and what survives a
/// relaunch. Public downloads keep their records under `System Resources/Transfers`; private ones
/// live sealed inside the private library and exist only while it is open.
@MainActor final class DownloadCenter: ObservableObject {
    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var settings = DownloadSettings.load()
    /// The private library's download folder and its name, while it is open.
    @Published private(set) var vaultFolder: (id: UUID?, name: String)?
    /// A download waiting for a fresh link (the person opened its page again).
    @Published var refreshing: UUID?
    /// A short message for the downloads screen.
    @Published var notice: String?
    @Published private(set) var vaultOpen = false

    let transferRoot: URL
    let publicStore: PublicStore
    let vault: VaultStore
    let writer: RecordWriter
    /// Cookies of a browser profile (set by the app).
    var cookies: @MainActor (UUID?) async -> [HTTPCookie] = { _ in [] }
    /// Starts a WebKit download for a request a server refused to the download engine.
    var webFallback: (@MainActor (_ request: URLRequest, _ session: UUID?, _ media: Bool) -> Bool)?
    /// Opens a saved download (set by the app).
    var opener: (@MainActor (DownloadItem) -> Void)?
    var revealer: (@MainActor (DownloadItem) -> Void)?
    /// Opens a download's page in the browser (to refresh its link).
    var pageOpener: (@MainActor (URL) -> Void)?

    var records: [UUID: DownloadRecord] = [:]
    var running: [UUID: Running] = [:]
    var initialCookies: [UUID: [HTTPCookie]] = [:]
    /// Advanced Detection: what was found for a download, the cookies that came with it, and a plan
    /// read again for one track that the next may share. Memory only.
    var found: [UUID: (video: ExtractedVideo, at: Date)] = [:]
    var foundCookies: [UUID: [HTTPCookie]] = [:]
    var renewedPlans: [UUID: (plan: StreamPlan, at: Date)] = [:]
    /// Files whose address was already read again in this run.
    var renewedFiles: Set<UUID> = []
    var suspended: Set<UUID> = []
    /// Stopped to start again at once with new settings (not a pause).
    var requeue: Set<UUID> = []
    var inForeground = true
    private var receipts: [DownloadReceipt] = []
    private var ticker: Task<Void, Never>?
    private var meters: [UUID: (time: ContinuousClock.Instant, bytes: Int64)] = [:]
    private var notificationsAsked = false

    struct Running {
        var task: Task<Void, Never>
        var token = UUID()
        var recording: RecordingControl?
    }

    init(documents: URL, publicStore: PublicStore, vault: VaultStore) {
        transferRoot = documents.appendingPathComponent("System Resources/Transfers", isDirectory: true)
        self.publicStore = publicStore
        self.vault = vault
        writer = RecordWriter(root: transferRoot, vault: vault)
        NetworkMonitor.shared.allowExpensive(settings.cellular)
        loadPublic()
    }

    /// The rows of the library that is open.
    var visible: [DownloadItem] { items.filter { $0.isPrivate == vaultOpen } }
    var activeCount: Int { visible.count { $0.state.active || $0.state == .queued } }
    /// How far the running downloads are together; nil when none runs.
    var activeProgress: Double? {
        let running = visible.filter { $0.state.active || $0.state == .queued }
        guard !running.isEmpty else { return nil }
        return running.reduce(0) { $0 + ($1.progress ?? 0) } / Double(running.count)
    }

    // MARK: Settings

    func change(_ update: (inout DownloadSettings) -> Void) {
        var value = settings
        update(&value)
        value = value.sanitized
        guard value != settings else { return }
        let limitChanged = value.activeDownloads != settings.activeDownloads
        let networkChanged = value.cellular != settings.cellular
        settings = value
        value.save()
        if networkChanged {
            NetworkMonitor.shared.allowExpensive(value.cellular)
            // Each download's connections keep the cellular rule they started with: start them again.
            for (id, run) in running { requeue.insert(id); run.task.cancel() }
        }
        if limitChanged { drain() }
    }

    /// The private library's download folder (nil: "Downloads" at the top).
    func setVaultFolder(_ id: UUID?) {
        guard vaultOpen else { return }
        Task {
            let name: String
            if let id, let item = try? await vault.item(id) { name = item.name } else { name = "Downloads" }
            vaultFolder = (id, name)
            if let data = try? JSONEncoder().encode(VaultDownloadSettings(folder: id)) { try? await vault.saveDownloadSettings(data) }
        }
    }

    // MARK: Starting

    /// Adds a download to the queue. Returns its id, or nil when it was refused (the reason is in `notice`).
    @discardableResult
    func enqueue(_ request: DownloadRequest, again: Bool = false) -> UUID? {
        guard HTTPPolicy.allowed(request.url) else { notice = "Enter a valid HTTP or HTTPS address."; return nil }
        let privately = request.privately
        guard !privately || vaultOpen else { notice = "Open the private library to download into it."; return nil }
        let library = items.filter { $0.isPrivate == privately }
        // The same address from another browser profile (signed in elsewhere) is another download.
        if let existing = library.first(where: { item in
            guard item.source == request.url, !item.state.isFinal, let record = records[item.id] else { return false }
            return record.selection == request.selection && record.record == request.record && record.session == request.session
        }) {
            notice = "“\(existing.name)” is already in Downloads."
            if existing.state == .paused || existing.state == .expired || existing.state.isFailure { resume(existing.id) }
            return existing.id
        }
        if !again, !request.record, let saved = library.first(where: { $0.source == request.url && $0.state == .completed && records[$0.id] == nil && $0.selectionKey == key(request.selection) }) {
            notice = "Already downloaded as “\(saved.name)”. Use Download Again on it to fetch another copy."
            return nil
        }
        guard library.count(where: { !$0.state.isFinal }) < 2000 else { notice = "Downloads is full. Remove unfinished downloads first."; return nil }
        let id = UUID()
        let name = request.nameHint.map { DownloadPolicy.filename($0, mime: nil) } ?? request.title.map(Self.streamName) ?? DownloadPolicy.filename(request.url.lastPathComponent, mime: nil)
        var record = DownloadRecord(id: id, source: request.url, page: request.page, session: request.session, userAgent: request.userAgent, title: request.title,
                                    kind: request.kind, mediaIntent: request.mediaIntent, name: name, destination: request.destination, selection: request.selection,
                                    record: request.record, webFallback: request.webFallback)
        record.headers = request.headers
        if request.extracted {
            record.extraction = request.url
            if let video = request.found { found[id] = (video, Date()); record.extractedID = video.id }
        } else if request.kind == .file { record.file = FileCheckpoint(url: request.url, name: name) }
        records[id] = record
        if let cookies = request.cookies { initialCookies[id] = cookies }
        if let selection = request.selection { selections[id] = selection }
        var item = DownloadItem(id: id, name: name, state: .queued, stream: request.kind == .stream, live: request.record, isPrivate: privately, source: request.url, page: request.page)
        item.detail = request.selection.map { _ in "Waiting" }
        item.selectionKey = key(request.selection)
        item.extracted = request.extracted
        items.insert(item, at: 0)
        writer.save(record, privately: privately)
        notice = nil
        drain()
        return id
    }

    func key(_ selection: StreamSelection?) -> String { selection.map { ($0.video ?? "") + "|" + $0.audio.joined(separator: ",") } ?? "" }

    /// A file name from a title: no separators or control characters, at most 180 bytes.
    static func streamName(_ title: String) -> String {
        let cleaned = title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !"/\\:*?\"<>|".unicodeScalars.contains($0) }.map(String.init).joined()
        var name = ""
        for character in cleaned.trimmingCharacters(in: .whitespacesAndNewlines) {
            if name.utf8.count + String(character).utf8.count > 180 { break }
            name.append(character)
        }
        name = name.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return name.isEmpty ? "Video" : name
    }

    /// Starts queued downloads while there is room.
    func drain() {
        let limit = settings.activeDownloads
        while running.count < limit {
            guard let next = items.last(where: { $0.state == .queued && ($0.isPrivate == false || vaultOpen) && running[$0.id] == nil && records[$0.id] != nil }) else { break }
            launch(next.id)
        }
        updateTicker()
    }

    private func launch(_ id: UUID) {
        renewedFiles.remove(id)
        update(id) { $0.state = .preparing; $0.speed = 0 }
        let token = UUID()
        let recording = records[id]?.record == true ? RecordingControl() : nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(id, token: token)
        }
        running[id] = Running(task: task, token: token, recording: recording)
    }

    // MARK: Controls

    func pause(_ id: UUID) {
        guard var record = records[id] else { return }
        record.paused = true
        records[id] = record
        requeue.remove(id)
        if let task = running[id]?.task { task.cancel() }
        else { update(id) { $0.state = .paused; $0.speed = 0 }; save(id) }
    }
    func resume(_ id: UUID) {
        guard var record = records[id], running[id] == nil else { return }
        record.paused = false; record.failure = nil
        if record.expired { record.expired = false; if record.extraction != nil { record.replan = true } }
        records[id] = record
        suspended.remove(id)
        update(id) { $0.state = .queued }
        save(id)
        drain()
    }
    func pauseAll() { for item in visible where item.state.active || item.state == .queued { pause(item.id) } }
    func resumeAll() { for item in visible where item.state == .paused || item.state.isFailure || item.state == .expired { resume(item.id) } }
    /// Ends a live recording and saves what was recorded.
    func stopRecording(_ id: UUID) {
        running[id]?.recording?.finish()
        update(id) { $0.detail = "Stopping…" }
    }

    /// Starts over from nothing (after the file changed on the server).
    func restart(_ id: UUID) {
        guard var record = records[id] else { return }
        running[id]?.task.cancel()
        let privately = items.first { $0.id == id }?.isPrivate ?? false
        Task {
            while running[id] != nil { try? await Task.sleep(for: .milliseconds(50)) }
            await writer.discard(id, privately: privately)
            record.file = record.kind == .file && record.extraction == nil ? FileCheckpoint(url: record.source, name: record.name) : nil
            record.plan = nil; record.stream = nil; record.paused = false; record.failure = nil; record.expired = false; record.changed = false
            records[id] = record
            update(id) { $0.state = .queued; $0.received = 0; $0.total = nil; $0.pieces = nil }
            save(id)
            drain()
        }
    }

    /// Removes a download from the list; unfinished data is deleted, a saved file is kept.
    func remove(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        running[id]?.task.cancel()
        items.removeAll { $0.id == id }
        requeue.remove(id)
        externalCancels.removeValue(forKey: id)?()
        let unfinished = records.removeValue(forKey: id) != nil
        initialCookies[id] = nil; forgetFound(id)
        if refreshing == id { refreshing = nil }
        if unfinished {
            Task { while running[id] != nil { try? await Task.sleep(for: .milliseconds(50)) }; await writer.discard(id, privately: item.isPrivate) }
        }
        if !item.isPrivate, receipts.contains(where: { $0.id == id }) { receipts.removeAll { $0.id == id }; saveReceipts() }
        updateTicker()
    }
    func clearFinished() { for item in visible where item.state == .completed { remove(item.id) } }

    /// Downloads a finished item again.
    func downloadAgain(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }), let source = item.source else { return }
        // A saved stream's name ends with its quality ("Show (1080p)"); the new copy adds its own.
        var title = (item.name as NSString).deletingPathExtension
        if let quality = item.detail, title.hasSuffix(" (\(quality))") { title = String(title.dropLast(quality.count + 3)) }
        enqueue(DownloadRequest(url: source, page: item.page, title: item.stream || item.extracted ? title : nil, kind: item.stream || item.extracted ? .stream : .file,
                                selection: item.selectionKey.isEmpty ? nil : selections[id], webFallback: item.external, privately: item.isPrivate, extracted: item.extracted), again: true)
    }
    var selections: [UUID: StreamSelection] = [:]

    func forgetFound(_ id: UUID) { found[id] = nil; foundCookies[id] = nil; renewedPlans[id] = nil; renewedFiles.remove(id) }
    /// Whether a download finds its new address by itself (Advanced Detection reads its page again).
    func renewsItself(_ id: UUID) -> Bool { records[id]?.extraction != nil }

    /// The next media the person picks gives this download its new address.
    func beginRefresh(_ id: UUID) { refreshing = id; notice = "Play or pick the video again on its page; the download continues with the new link." }

    func isRefreshing(session: UUID, privately: Bool) -> Bool {
        guard let id = refreshing else { return false }
        return records[id]?.session == session && items.contains { $0.id == id && $0.isPrivate == privately }
    }

    /// Gives an expired download a new address. Returns its id, or nil when no refresh was pending.
    func consumeRefresh(_ url: URL, page: URL?, userAgent: String?, session: UUID, privately: Bool) -> UUID? {
        guard let id = refreshing, var record = records[id] else { refreshing = nil; return nil }
        guard let item = items.first(where: { $0.id == id }), item.isPrivate == privately, record.session == session else { return nil }
        refreshing = nil
        record.source = url
        if let page { record.page = page }
        if let userAgent { record.userAgent = userAgent }
        record.expired = false; record.failure = nil; record.paused = false
        if record.kind == .file { record.file?.url = url }
        else { record.replan = true }
        records[id] = record
        update(id) { $0.source = url; $0.state = .queued }
        save(id)
        notice = "Continuing “\(record.name)” with the new link."
        drain()
        return id
    }

    // MARK: Downloads WebKit runs

    /// A download WebKit writes itself (forms, page blobs, refused requests); it joins the list.
    func beginExternal(name: String, source: URL?, privately: Bool, cancel: (@MainActor () -> Void)? = nil) -> UUID {
        let id = UUID()
        var item = DownloadItem(id: id, name: name, state: .downloading, isPrivate: privately, source: source)
        item.external = true
        items.insert(item, at: 0)
        if let cancel { externalCancels[id] = cancel }
        return id
    }
    /// How to stop each download WebKit runs.
    private var externalCancels: [UUID: @MainActor () -> Void] = [:]
    func externalProgress(_ id: UUID, received: Int64, total: Int64?) {
        update(id) { item in
            let now = Date()
            if let last = item.finished, now.timeIntervalSince(last) > 0, received >= item.received {
                let speed = Double(received - item.received) / now.timeIntervalSince(last)
                item.speed = item.speed > 0 ? item.speed * 0.7 + speed * 0.3 : speed
            }
            item.finished = now
            item.received = received; item.total = total; item.connections = 1
        }
    }
    func failExternal(_ id: UUID, error: Error) {
        externalCancels[id] = nil
        let message = error is CancellationError ? "Cancelled" : FileJob.message(error)
        update(id) { $0.state = .failed(message); $0.speed = 0; $0.finished = nil }
    }
    /// Moves a finished WebKit download into the download folder of its library.
    func finishExternal(_ id: UUID, file: URL, name: String) async {
        externalCancels[id] = nil
        guard let item = items.first(where: { $0.id == id }) else { try? FileManager.default.removeItem(at: file); return }
        defer { try? FileManager.default.removeItem(at: file) }
        update(id) { $0.state = .finishing; $0.speed = 0 }
        let record = DownloadRecord(id: id, source: item.source ?? URL(string: "https://localhost")!, kind: .file, name: name)
        do {
            let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let saved: Saved
            if item.isPrivate {
                guard vaultOpen else { throw FMError.locked }
                let parent = try await vaultParent(for: record, name: name)
                let made = try await vault.importFile(file, name: name, parent: parent)
                saved = Saved(location: .vaultItem(made.id), name: made.name, folder: await vaultFolderName(parent), size: size)
            } else {
                let target = try await publicFolder(for: record, name: name)
                let path = try await publicStore.adopt(file, named: name, in: target)
                saved = Saved(location: .publicPath(path), name: (path as NSString).lastPathComponent, folder: target, size: size)
                remember(DownloadReceipt(id: id, name: saved.name, path: path, date: Date(), size: size, source: item.source))
            }
            update(id) { $0.state = .completed; $0.name = saved.name; $0.location = saved.location; $0.folderName = saved.folder; $0.received = size; $0.total = size; $0.finished = Date() }
            if let done = items.first(where: { $0.id == id }) { notifyFinished(done) }
        } catch { failExternal(id, error: error) }
    }

    /// Saves bytes made in the app (a page saved as PDF, an article) like a finished download.
    func saveGenerated(_ data: Data, name: String, privately: Bool) async throws {
        let staged = try StagingArea.freshURL()
        try data.write(to: staged, options: [.withoutOverwriting, .completeFileProtection])
        let id = beginExternal(name: name, source: nil, privately: privately)
        await finishExternal(id, file: staged, name: name)
        if case .failed(let message)? = items.first(where: { $0.id == id })?.state { throw FMError.unsupported(message) }
    }

    // MARK: Item updates

    func update(_ id: UUID, _ change: (inout DownloadItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[index]
        change(&item)
        if item != items[index] { items[index] = item }
    }

    func save(_ id: UUID) {
        guard let record = records[id], let item = items.first(where: { $0.id == id }) else { return }
        writer.save(record, privately: item.isPrivate)
    }

    /// Progress from an engine (throttled to four updates a second per download).
    func report(_ id: UUID, token: UUID, received: Int64, total: Int64?, connections: Int, pieces: (Int, Int)? = nil, state: DownloadItem.State = .downloading) {
        guard running[id]?.token == token else { return }
        let now = ContinuousClock.now
        var speed: Double?
        if let meter = meters[id] {
            let interval = now - meter.time
            guard interval >= .milliseconds(250) || state != .downloading else { return }
            let seconds = Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18
            if received >= meter.bytes, seconds > 0 { speed = Double(received - meter.bytes) / seconds }
        }
        meters[id] = (now, received)
        update(id) { item in
            item.received = received
            if let total { item.total = total }
            item.connections = connections
            if let pieces { item.pieces = (pieces.0, pieces.1) }
            if let speed { item.speed = item.speed > 0 ? item.speed * 0.7 + speed * 0.3 : speed }
            item.state = Self.networkState(state)
        }
    }

    /// `state`, unless the network keeps downloads waiting (offline, or only cellular while it is off).
    static func networkState(_ state: DownloadItem.State) -> DownloadItem.State {
        let monitor = NetworkMonitor.shared
        if monitor.online { return state }
        return monitor.waitingForWiFi ? .waitingForWiFi : .waitingForNetwork
    }

    private func updateTicker() {
        if running.isEmpty { ticker?.cancel(); ticker = nil; return }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                for id in self.running.keys {
                    self.update(id) { item in
                        if item.state == .downloading || item.state.waiting {
                            item.state = Self.networkState(.downloading)
                            if item.state.waiting { item.speed = 0 }
                        }
                        // Speed decays when nothing arrives.
                        if let meter = self.meters[id], ContinuousClock.now - meter.time > .seconds(2) { item.speed *= 0.5; if item.speed < 1 { item.speed = 0 } }
                    }
                }
            }
        }
    }

    // MARK: Lifecycle

    /// The app is leaving the screen: downloads keep going for the time iPadOS grants.
    func enteredBackground() { inForeground = false }
    /// Background time is over: save where everything is; it resumes on return.
    func suspend() {
        for (id, run) in running {
            suspended.insert(id)
            run.task.cancel()
        }
    }
    func becameActive() {
        inForeground = true
        let waiting = suspended
        suspended = []
        for id in waiting where records[id] != nil { resume(id) }
        drain()
    }

    /// The private library opened: its unfinished downloads come back (paused ones stay paused).
    func openPrivate() async {
        vaultOpen = true
        let settingsData = await vault.downloadSettings()
        let chosen = settingsData.flatMap { try? JSONDecoder().decode(VaultDownloadSettings.self, from: $0) }?.folder
        var name = "Downloads"
        if let chosen, let item = try? await vault.item(chosen), item.folder { name = item.name }
        vaultFolder = (chosen, name)
        let states = await vault.transferStates()
        guard vaultOpen else { return }
        for (id, data) in states.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let record = try? JSONDecoder().decode(DownloadRecord.self, from: data), record.id == id, records[id] == nil else { continue }
            records[id] = record
            items.append(Self.item(for: record, privately: true))
        }
        items.sort { $0.created > $1.created }
        drain()
    }

    /// The private library is locking: its downloads stop and are saved (sealed) before it closes.
    func closePrivate() async {
        let privateIDs = Set(items.filter(\.isPrivate).map(\.id))
        // Stopped by the lock, not by the person: they continue when the library opens again.
        for id in privateIDs where running[id] != nil { suspended.insert(id); running[id]?.task.cancel() }
        while running.keys.contains(where: privateIDs.contains) { try? await Task.sleep(for: .milliseconds(20)) }
        await writer.flush()
        for id in privateIDs { records[id] = nil; initialCookies[id] = nil; forgetFound(id); suspended.remove(id); meters[id] = nil; selections[id] = nil }
        items.removeAll(where: \.isPrivate)
        if let refreshing, privateIDs.contains(refreshing) { self.refreshing = nil }
        vaultOpen = false
        vaultFolder = nil
        updateTicker()
        drain()
    }

    static func item(for record: DownloadRecord, privately: Bool) -> DownloadItem {
        var item = DownloadItem(id: record.id, name: record.name, state: .paused, stream: record.kind == .stream, live: record.record, created: record.created,
                                isPrivate: privately, source: record.source, page: record.page)
        item.extracted = record.extraction != nil
        if record.expired { item.state = .expired }
        else if record.changed { item.state = .changed }
        else if let failure = record.failure { item.state = .failed(failure) }
        else if !record.paused { item.state = .queued }
        if let file = record.file { item.received = file.done; item.total = file.total }
        if let progress = record.stream, let plan = record.plan {
            item.received = progress.tracks.reduce(0) { $0 + $1.length }
            item.pieces = (progress.tracks.reduce(0) { $0 + $1.appended }, plan.tracks.reduce(0) { $0 + $1.pieces.count })
            item.detail = plan.quality
        }
        return item
    }

    // MARK: Public records and receipts

    private func loadPublic() {
        let root = transferRoot
        Task {
            let loaded: ([DownloadRecord], [DownloadReceipt], [UUID]) = await BackgroundWork.runOrEmpty {
                var records: [DownloadRecord] = [], orphans: [UUID] = []
                let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
                for name in names.prefix(4000) {
                    guard let id = UUID(uuidString: name) else { continue }
                    let file = root.appendingPathComponent(name).appendingPathComponent("record.json")
                    if let data = try? BoundedIO.read(file, limit: 64 * 1_048_576), let record = try? JSONDecoder().decode(DownloadRecord.self, from: data), record.id == id {
                        records.append(record)
                    } else { orphans.append(id) }
                }
                let receipts = (try? BoundedIO.read(root.appendingPathComponent("Receipts.json"), limit: 4 * 1_048_576))
                    .flatMap { try? JSONDecoder().decode([DownloadReceipt].self, from: $0) } ?? []
                return (records, receipts, orphans)
            }
            // Data without a readable record is removed, unless it belongs to a download started
            // since launch (its folder can exist a moment before its record is written).
            for id in loaded.2 where records[id] == nil && running[id] == nil && !items.contains(where: { $0.id == id }) {
                Task { await writer.discard(id, privately: false) }
            }
            for record in loaded.0 where records[record.id] == nil {
                records[record.id] = record
                items.append(Self.item(for: record, privately: false))
            }
            let library = publicStore.root
            receipts = loaded.1.filter { receipt in
                (try? PathPolicy.child(receipt.path, of: library)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            }
            for receipt in receipts where !items.contains(where: { $0.id == receipt.id }) {
                items.append(DownloadItem(id: receipt.id, name: (receipt.path as NSString).lastPathComponent, state: .completed, received: receipt.size, total: receipt.size,
                                          created: receipt.date, finished: receipt.date, location: .publicPath(receipt.path),
                                          folderName: (receipt.path as NSString).deletingLastPathComponent, source: receipt.source))
            }
            items.sort { $0.created > $1.created }
            drain()
        }
    }

    func remember(_ receipt: DownloadReceipt) {
        receipts.removeAll { $0.id == receipt.id }
        receipts.insert(receipt, at: 0)
        if receipts.count > 300 { receipts.removeLast(receipts.count - 300) }
        saveReceipts()
    }

    private func saveReceipts() {
        let root = transferRoot, list = receipts
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(list) { try? data.write(to: root.appendingPathComponent("Receipts.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        }
    }

    // MARK: Notifications

    func notifyFinished(_ item: DownloadItem) {
        guard settings.notifyWhenDone, !inForeground else { return }
        let content = UNMutableNotificationContent()
        content.title = "Download finished"
        // Names from the private library never leave it.
        content.body = item.isPrivate ? "A download finished." : item.name
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil))
    }

    /// Asks for notification permission once, the first time downloads continue in the background.
    func askForNotifications() {
        guard settings.notifyWhenDone, !notificationsAsked, !running.isEmpty else { return }
        notificationsAsked = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}

extension DownloadItem.State {
    var isFinal: Bool { self == .completed }
    var isFailure: Bool { if case .failed = self { return true }; return self == .changed }
}

extension BackgroundWork {
    /// Runs blocking work off the main actor; a failure gives an empty value.
    static func runOrEmpty<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .utility) { work() }.value
    }
}
