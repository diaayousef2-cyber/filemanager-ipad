import SwiftUI
import UserNotifications
import FileManagerCore

/// Every download of the app: the queue, the engines, where files go, and what survives a
/// relaunch. Public downloads keep their records under `Application Support/Transfers`; private ones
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
    var cookies: @MainActor (UUID?) async throws -> [HTTPCookie] = { _ in [] }
    /// Starts a WebKit download for a request a server refused to the download engine.
    var webFallback: (@MainActor (_ request: URLRequest, _ session: UUID?, _ media: Bool) -> Bool)?
    /// Opens a saved download (set by the app).
    var opener: (@MainActor (DownloadItem) -> Void)?
    var revealer: (@MainActor (DownloadItem) -> Void)?
    /// Opens a download's page in the browser (to refresh its link).
    var pageOpener: (@MainActor (URL) -> Void)?

    var records: [UUID: DownloadRecord] = [:]
    private var unreadablePartials: Set<UUID> = []
    func hasResumableRecord(_ id: UUID) -> Bool { records[id] != nil }
    var running: [UUID: Running] = [:]
    private var privateRemovals: [UUID: Task<Void, Never>] = [:]
    private var privateEpoch = UUID()
    private(set) var activeVaultSession: UUID?
    private var restoringPrivate: Task<[DownloadRecord], Never>?
    private var admissionsSuspended = false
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
    var hasBackgroundWork: Bool { !running.isEmpty || !externalCancels.isEmpty || !externalPublications.isEmpty }
    var onBackgroundIdle: (@MainActor () -> Void)?
    private var externalPublications = Set<UUID>()
    private var externalOwners: [UUID: UUID] = [:]
    private var idleFlush: Task<Void, Never>?
    private var receipts: [DownloadReceipt] = []
    private var receiptsLoaded = false, receiptsDirty = false
    private var receiptWaiters: [CheckedContinuation<Void, Never>] = []
    private var ticker: Task<Void, Never>?
    private var meters: [UUID: (time: ContinuousClock.Instant, bytes: Int64)] = [:]
    private var notificationsAsked = false

    struct Running {
        var task: Task<Void, Never>
        var privately: Bool
        var token = UUID()
        var recording: RecordingControl?
    }

    init(support: URL, publicStore: PublicStore, vault: VaultStore) {
        transferRoot = support.appendingPathComponent("Transfers", isDirectory: true)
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
        guard vaultOpen, let session = activeVaultSession else { return }
        Task {
            let name: String
            if let id, let item = try? await vault.item(id) { name = item.name } else { name = "Downloads" }
            guard vaultOpen, activeVaultSession == session else { return }
            vaultFolder = (id, name)
            if let data = try? JSONEncoder().encode(VaultDownloadSettings(folder: id)) { try? await vault.saveDownloadSettings(data, session: session) }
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
        record.ownerSession = privately ? activeVaultSession : nil
        record.headers = request.headers; record.headerOrigin = request.url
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
        while !admissionsSuspended, running.count < limit {
            guard let next = items.last(where: { $0.state == .queued && ($0.isPrivate == false || vaultOpen) && running[$0.id] == nil && records[$0.id] != nil }) else { break }
            launch(next.id, privately: next.isPrivate)
        }
        updateTicker()
    }

    private func launch(_ id: UUID, privately: Bool) {
        renewedFiles.remove(id)
        update(id) { $0.state = .preparing; $0.speed = 0 }
        let token = UUID()
        let recording = records[id]?.record == true ? RecordingControl() : nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(id, token: token)
        }
        running[id] = Running(task: task, privately: privately, token: token, recording: recording)
    }

    // MARK: Controls

    func pause(_ id: UUID) {
        guard var record = records[id] else { return }
        record.paused = true
        suspended.remove(id)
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
        guard record.webKitResponse != true else { notice = "Start a new download from the original page. Its one-time request cannot be replayed."; return }
        let previous = running[id]?.task
        requeue.remove(id)
        previous?.cancel()
        let privately = items.first { $0.id == id }?.isPrivate ?? false
        Task {
            await previous?.value
            guard records[id] != nil, running[id] == nil, !privately || vaultOpen else { return }
            if !privately, FileManager.default.fileExists(atPath: writer.folder(id).appendingPathComponent("publish-" + id.uuidString + ".json").path) {
                notice = "This download already started saving its output. Resume to finish it, or remove it from Downloads before starting a new copy."
                return
            }
            guard await writer.discard(id, privately: privately, session: record.ownerSession) else { notice = "The download could not be reset. Try again."; return }
            guard records[id] != nil, running[id] == nil, !privately || vaultOpen else { return }
            record.file = record.kind == .file && record.extraction == nil ? FileCheckpoint(url: record.source, name: record.name) : nil
            record.plan = nil; record.planReference = nil; record.stream = nil; record.paused = false; record.failure = nil; record.expired = false; record.changed = false
            record.finalForm = nil; record.finalShifts = nil; record.terminalItem = nil; record.terminalBytes = nil
            records[id] = record
            update(id) { $0.state = .queued; $0.received = 0; $0.total = nil; $0.pieces = nil }
            save(id)
            drain()
        }
    }

    /// Removes a download from the list; unfinished data is deleted, a saved file is kept.
    func remove(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let session = records[id]?.ownerSession ?? activeVaultSession
        let previous = running[id]?.task
        previous?.cancel()
        items.removeAll { $0.id == id }
        requeue.remove(id)
        externalCancels.removeValue(forKey: id)?()
        let retained = unreadablePartials.remove(id) != nil
        let unfinished = records.removeValue(forKey: id) != nil || retained
        initialCookies[id] = nil; forgetFound(id)
        if refreshing == id { refreshing = nil }
        if unfinished {
            let removal = Task {
                await previous?.value
                if !(await writer.discard(id, privately: item.isPrivate, session: session)) { notice = "The unfinished download could not be removed from storage." }
                privateRemovals[id] = nil
            }
            if item.isPrivate { privateRemovals[id] = removal }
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
        if privately { externalOwners[id] = activeVaultSession }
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
    /// WebKit writes public one-use responses exactly once, into recoverable
    /// app-owned storage. Its delegate receives the path only after this record
    /// is durable, without blocking UIKit on a filesystem synchronization.
    func publicWebDestination(_ id: UUID, name: String, source: URL?) async throws -> URL {
        guard items.contains(where: { $0.id == id && !$0.isPrivate }) else { throw CancellationError() }
        var record = DownloadRecord(id: id, source: source ?? URL(fileURLWithPath: "/"), kind: .file, name: name)
        record.webKitResponse = true
        records[id] = record
        writer.save(record, privately: false)
        let unsaved = await writer.flush()
        guard records[id] != nil else { throw CancellationError() }
        guard !unsaved.contains(.record(id, privately: false)) else { throw FMError.unsupported("The browser download could not be prepared for safe storage.") }
        return try PathPolicy.child("web-receiving", of: writer.folder(id))
    }

    func failExternal(_ id: UUID, error: Error) {
        externalOwners[id] = nil
        defer { flushIfBackgroundIdle() }
        externalCancels[id] = nil
        var message = error is CancellationError ? "Cancelled" : FileJob.message(error)
        if var record = records[id], record.webKitResponse == true {
            message += " The browser response was kept; its one-time request will not be repeated."
            record.failure = message; records[id] = record; save(id)
            update(id) { $0.external = false }
        }
        update(id) { $0.state = .failed(message); $0.speed = 0; $0.finished = nil }
    }
    /// Moves a finished WebKit download into the download folder of its library.
    func finishExternal(_ id: UUID, file: URL, name: String) async {
        externalPublications.insert(id)
        defer { externalPublications.remove(id); flushIfBackgroundIdle() }
        externalCancels[id] = nil
        guard let item = items.first(where: { $0.id == id }) else { try? FileManager.default.removeItem(at: file); return }
        if !item.isPrivate, let record = records[id], record.webKitResponse == true {
            update(id) { $0.state = .finishing; $0.speed = 0 }
            do {
                let job = writer.folder(id)
                guard file.standardizedFileURL == (try PathPolicy.child("web-receiving", of: job)).standardizedFileURL else { throw FMError.invalidPath }
                try await BackgroundWork.run { try PublicStore.confirmWebDownload(in: job) }
                guard records[id] != nil else { return }
                update(id) { $0.state = .queued; $0.external = false }; drain()
            } catch { failExternal(id, error: error) }
            return
        }
        defer { try? FileManager.default.removeItem(at: file) }
        update(id) { $0.state = .finishing; $0.speed = 0 }
        let record = DownloadRecord(id: id, source: item.source ?? URL(string: "https://localhost")!, kind: .file, name: name)
        do {
            let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let saved: Saved
            if item.isPrivate {
                guard let owner = externalOwners[id], owner == activeVaultSession, vaultOpen else { throw FMError.locked }
                let parent = try await vaultParent(for: record, name: name, session: owner)
                let made = try await vault.importFile(file, name: name, parent: parent, session: owner)
                saved = Saved(location: .vaultItem(made.id), name: made.name, folder: await vaultFolderName(parent), size: size)
            } else {
                let target = try await publicFolder(for: record, name: name)
                let path = try await publicStore.adopt(file, named: name, in: target)
                saved = Saved(location: .publicPath(path), name: (path as NSString).lastPathComponent, folder: target, size: size)
            }
            finishExternalRow(id, saved: saved, source: item.source)
        } catch { failExternal(id, error: error) }
    }

    /// Saves bytes made in the app (a page saved as PDF, an article) like a finished download.
    func saveGenerated(_ data: Data, name: String, privately: Bool, session: UUID? = nil) async throws {
        guard !privately || (session != nil && session == activeVaultSession && vaultOpen) else { throw FMError.locked }
        try Task.checkCancellation()
        let id = beginExternal(name: name, source: nil, privately: privately)
        update(id) { $0.state = .finishing }
        let record = DownloadRecord(id: id, source: URL(fileURLWithPath: "/"), kind: .file, name: name)
        do {
            let size = Int64(data.count), saved: Saved
            if privately {
                let parent = try await vaultParent(for: record, name: name, session: session)
                // Do not put a plaintext PDF or article on disk just to read it
                // back into the vault. importStream writes only the final encrypted bytes.
                let item = try await vault.importStream(length: size, name: name, parent: parent, source: DataByteSource(data), session: session)
                saved = Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(parent), size: size)
            } else {
                let folder = try await publicFolder(for: record, name: name)
                let path = try await publicStore.save(data, named: name, in: folder)
                saved = Saved(location: .publicPath(path), name: (path as NSString).lastPathComponent, folder: folder, size: size)
            }
            guard !privately || (vaultOpen && session == activeVaultSession) else { throw FMError.locked }
            finishExternalRow(id, saved: saved, source: nil)
        } catch { failExternal(id, error: error); throw error }
    }

    private func finishExternalRow(_ id: UUID, saved: Saved, source: URL?) {
        externalOwners[id] = nil
        if case .publicPath(let path) = saved.location {
            remember(DownloadReceipt(id: id, name: saved.name, path: path, date: Date(), size: saved.size, source: source))
        }
        update(id) { $0.state = .completed; $0.name = saved.name; $0.location = saved.location; $0.folderName = saved.folder; $0.received = saved.size; $0.total = saved.size; $0.finished = Date() }
        if let done = items.first(where: { $0.id == id }) { notifyFinished(done) }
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
        if running.isEmpty { ticker?.cancel(); ticker = nil; flushIfBackgroundIdle(); return }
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
    func enteredBackground() {
        inForeground = false
        if !hasBackgroundWork { admissionsSuspended = true }
    }

    /// backgroundTimeRemaining can briefly report an unbounded estimate. A
    /// real budget retains 3–8 seconds for storage, without an idle polling timer.
    nonisolated static func backgroundCheckpointDelay(_ remaining: TimeInterval) -> TimeInterval {
        guard remaining.isFinite, remaining >= 0, remaining <= 600 else { return 15 }
        return max(0, remaining - min(8, max(3, remaining / 4)))
    }
    /// Background time is over: save where everything is; it resumes on return.
    func suspend() {
        admissionsSuspended = true
        for (id, run) in running {
            suspended.insert(id)
            run.task.cancel()
        }
    }
    /// Called early while the lease still has a write budget. Waiting here
    /// suspends Swift tasks, never blocks the main thread or expiration handler.
    func checkpointForBackground() async {
        let active = running.values.map(\.task)
        suspend()
        for task in active { if Task.isCancelled { return }; await task.value }
        if !Task.isCancelled { _ = await writer.flush() }
    }

    private func flushIfBackgroundIdle() {
        guard !inForeground, !hasBackgroundWork, onBackgroundIdle != nil, idleFlush == nil else { return }
        idleFlush = Task { [weak self] in
            guard let self else { return }
            _ = await writer.flush()
            if !Task.isCancelled {
                idleFlush = nil
                if !inForeground, !hasBackgroundWork { onBackgroundIdle?() }
            }
        }
    }

    func becameActive() {
        idleFlush?.cancel(); idleFlush = nil
        inForeground = true; admissionsSuspended = false
        for id in suspended {
            guard let record = records[id], !record.paused,
                  items.contains(where: { $0.id == id && (!$0.isPrivate || vaultOpen) }) else { continue }
            suspended.remove(id)
            // The old cancellation may not have unwound yet. Queue its next
            // run in fail(), instead of silently leaving the item paused.
            if running[id] != nil { requeue.insert(id) } else { resume(id) }
        }
        drain()
    }

    /// The private library opened: its unfinished downloads come back (paused ones stay paused).
    func openPrivate() async {
        let epoch = UUID()
        privateEpoch = epoch; activeVaultSession = nil; vaultOpen = false
        guard let session = try? await vault.metadataSession(), privateEpoch == epoch else { return }
        activeVaultSession = session; vaultOpen = true
        restoringPrivate?.cancel(); restoringPrivate = nil
        let settingsData = await vault.downloadSettings()
        guard privateEpoch == epoch else { return }
        let chosen = settingsData.flatMap { try? JSONDecoder().decode(VaultDownloadSettings.self, from: $0) }?.folder
        var name = "Downloads"
        if let chosen, let item = try? await vault.item(chosen), item.folder { name = item.name }
        guard privateEpoch == epoch else { return }
        vaultFolder = (chosen, name)
        guard let index = await vault.transferStateIndex(), privateEpoch == epoch else { return }
        // Decrypt/decode one checkpoint at a time. Holding all the raw JSONs
        // alongside every decoded plan could otherwise consume many gigabytes.
        let store = vault
        let restore = Task.detached(priority: .utility) { () -> [DownloadRecord] in
            let decoder = JSONDecoder()
            var restored: [DownloadRecord] = []
            for id in index.ids {
                guard !Task.isCancelled else { return [] }
                guard let data = await store.transferState(id, session: index.session), !Task.isCancelled,
                      var record = try? decoder.decode(DownloadRecord.self, from: data), record.id == id else { continue }
                record.ownerSession = index.session; restored.append(record)
            }
            return restored
        }
        restoringPrivate = restore
        let restored = await restore.value
        guard privateEpoch == epoch, vaultOpen else { return }
        restoringPrivate = nil
        var rows: [DownloadItem] = []
        for record in restored where records[record.id] == nil {
            records[record.id] = record
            rows.append(Self.item(for: record, privately: true))
        }
        items.append(contentsOf: rows)
        items.sort { $0.created > $1.created }
        drain()
    }

    /// The private library is locking: its downloads stop and are saved (sealed) before it closes.
    func closePrivate() async {
        // Stop admitting new private jobs before waiting on cancelled ones.
        // Their completion callbacks call drain(), including during this wait.
        vaultOpen = false; privateEpoch = UUID(); activeVaultSession = nil
        let restore = restoringPrivate
        restoringPrivate = nil; restore?.cancel()
        let privateIDs = Set(items.filter(\.isPrivate).map(\.id)).union(running.compactMap { $0.value.privately ? $0.key : nil })
        for id in privateIDs { externalCancels.removeValue(forKey: id)?() }
        let removals = Array(privateRemovals.values)
        // Stopped by the lock, not by the person: they continue when the library opens again.
        let stopping = privateIDs.compactMap { id -> Task<Void, Never>? in
            guard let task = running[id]?.task else { return nil }
            suspended.insert(id); task.cancel()
            return task
        }
        for task in stopping { await task.value }
        for task in removals { await task.value }
        if let restore { _ = await restore.value }
        let unsaved = await writer.flush(endingPrivateSession: true)
        if unsaved.contains(where: { $0.isPrivate }) {
            notice = "Some download progress could not be saved before locking. Previously saved checkpoints were kept."
        }
        for id in privateIDs { externalOwners[id] = nil; records[id] = nil; initialCookies[id] = nil; forgetFound(id); suspended.remove(id); meters[id] = nil; selections[id] = nil }
        items.removeAll(where: \.isPrivate)
        if let refreshing, privateIDs.contains(refreshing) { self.refreshing = nil }
        vaultFolder = nil
        updateTicker()
        drain()
    }

    static func item(for record: DownloadRecord, privately: Bool) -> DownloadItem {
        var item = DownloadItem(id: record.id, name: record.name, state: .paused, stream: record.kind == .stream, live: record.record, created: record.created,
                                isPrivate: privately, source: record.source, page: record.page)
        item.extracted = record.extraction != nil
        if record.expired { item.state = .expired }
        else if record.changed { item.state = .changed; item.detail = record.failure }
        else if let failure = record.failure { item.state = .failed(failure) }
        else if !record.paused { item.state = .queued }
        if let file = record.file {
            guard validFileLayout(file) else { item.state = .failed(invalidCheckpoint); return item }
            item.received = file.done; item.total = file.total
        }
        if let progress = record.stream, record.plan != nil || record.planReference != nil {
            guard let totals = streamTotals(progress, plan: record.plan, referencedPieces: record.planReference?.pieceCount) else {
                item.state = .failed(invalidCheckpoint); return item
            }
            item.received = totals.bytes; item.pieces = (totals.done, totals.total)
            item.detail = record.plan?.quality ?? record.planReference?.quality
        }
        return item
    }

    private static let invalidCheckpoint = "The saved download progress is invalid. Your partial files were kept."

    static func validFileLayout(_ file: FileCheckpoint) -> Bool {
        guard (0...DownloadPolicy.maximum).contains(file.sequential) else { return false }
        guard let total = file.total else { return file.blocks == nil }
        guard (0...DownloadPolicy.maximum).contains(total), file.sequential <= total else { return false }
        guard let blocks = file.blocks else { return true }
        return file.sequential == 0 && blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size)
    }

    // A decoded checkpoint is not trusted until these bounds hold. One pass over
    // tracks only; do not load the journal's piece pages merely to draw a row.
    static func streamTotals(_ progress: StreamProgress, plan: StreamPlan?, referencedPieces: Int?) -> (bytes: Int64, done: Int, total: Int)? {
        guard (1...256).contains(progress.tracks.count) else { return nil }
        let limit = DownloadPlanJournal.maxPieces
        var bytes: Int64 = 0, done = 0, total = 0
        if let plan {
            guard plan.tracks.count == progress.tracks.count else { return nil }
        } else {
            guard let referencedPieces, (0...limit).contains(referencedPieces) else { return nil }
            total = referencedPieces
        }
        for (index, track) in progress.tracks.enumerated() {
            guard (0...DownloadPolicy.maximum).contains(track.length), (0...(limit - done)).contains(track.appended),
                  track.seconds.isFinite, track.seconds >= 0 else { return nil }
            if let plan {
                let count = plan.tracks[index].pieces.count
                guard count <= limit - total, track.appended <= count else { return nil }
                total += count
            }
            // At most 256 validated 1-TiB tracks can be summed, including a large multitrack job.
            bytes += track.length; done += track.appended
        }
        return done <= total ? (bytes, done, total) : nil
    }

    // MARK: Public records and receipts

    private func loadPublic() {
        let root = transferRoot, library = publicStore.root
        Task {
            let loaded: ([DownloadRecord], [DownloadReceipt], [UUID]) = await BackgroundWork.runOrEmpty {
                var records: [DownloadRecord] = [], unreadable: [UUID] = []
                let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
                for name in names.prefix(4000) {
                    guard let id = UUID(uuidString: name) else { continue }
                    let folder = root.appendingPathComponent(name)
                    guard let attributes = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                          attributes.isDirectory == true, attributes.isSymbolicLink != true else { continue }
                    let file = folder.appendingPathComponent("record.json")
                    if let data = try? BoundedIO.read(file, limit: 64 * 1_048_576), let record = try? JSONDecoder().decode(DownloadRecord.self, from: data), record.id == id {
                        records.append(record)
                    } else { unreadable.append(id) }
                    // A temporarily unreadable checkpoint is not permission to delete
                    // the user's partial file. Only an explicit removal clears it.
                }
                let receipts = (try? BoundedIO.read(root.appendingPathComponent("Receipts.json"), limit: 4 * 1_048_576))
                    .flatMap { try? JSONDecoder().decode([DownloadReceipt].self, from: $0) } ?? []
                let verified = receipts.filter { receipt in
                    guard let url = try? PathPolicy.child(receipt.path, of: library) else { return false }
                    if let expected = receipt.identity { return PublishedDownload.identity(at: url) == expected }
                    return FileManager.default.fileExists(atPath: url.path)
                }
                return (records, verified, unreadable)
            }
            // A verified terminal receipt was saved only after all selected
            // outputs. It wins over stale or partially removed checkpoint files.
            let terminal = Set(loaded.1.compactMap { $0.identity != nil ? $0.id : nil })
            let stale = Set(loaded.0.map(\.id)).union(loaded.2).intersection(terminal)
            for id in loaded.2 where !terminal.contains(id) && records[id] == nil && running[id] == nil && !items.contains(where: { $0.id == id }) {
                unreadablePartials.insert(id)
                items.append(DownloadItem(id: id, name: "Unfinished download", state: .failed("Partial files were kept because the resume record couldn’t be read. Relaunch to retry, or remove this item to discard them.")))
            }
            for record in loaded.0 where !terminal.contains(record.id) && records[record.id] == nil {
                records[record.id] = record
                items.append(Self.item(for: record, privately: false))
            }
            // An in-memory save can finish while startup is still reading old receipts.
            // Merge before the first write so neither side can erase the other.
            var seen = Set(receipts.map(\.id))
            receipts += loaded.1.filter { seen.insert($0.id).inserted }
            if receipts.count > 300 { receipts.removeLast(receipts.count - 300) }
            receiptsLoaded = true
            for waiter in receiptWaiters { waiter.resume() }
            receiptWaiters.removeAll()
            if receiptsDirty { saveReceipts() }
            for receipt in receipts where !items.contains(where: { $0.id == receipt.id }) {
                items.append(DownloadItem(id: receipt.id, name: (receipt.path as NSString).lastPathComponent, state: .completed, received: receipt.size, total: receipt.size,
                                          created: receipt.date, finished: receipt.date, location: .publicPath(receipt.path),
                                          folderName: (receipt.path as NSString).deletingLastPathComponent, source: receipt.source))
            }
            items.sort { $0.created > $1.created }
            drain()
            for id in stale where records[id] == nil && running[id] == nil { _ = await writer.discard(id, privately: false) }
        }
    }

    /// Also handles an immediate small download finishing before startup has
    /// loaded older receipts. Never replace the old list with a partial one.
    func persistReceipt(_ receipt: DownloadReceipt) async throws {
        if !receiptsLoaded { await withCheckedContinuation { receiptWaiters.append($0) } }
        guard records[receipt.id] != nil else { throw CancellationError() }
        remember(receipt)
        let unsaved = await writer.flush()
        guard !unsaved.contains(.receipts) else {
            throw FMError.unsupported("The download is saved, but its completion record could not be written. Resume to finish without another download.")
        }
    }

    func remember(_ receipt: DownloadReceipt) {
        receipts.removeAll { $0.id == receipt.id }
        receipts.insert(receipt, at: 0)
        if receipts.count > 300 { receipts.removeLast(receipts.count - 300) }
        saveReceipts()
    }

    private func saveReceipts() {
        guard receiptsLoaded else { receiptsDirty = true; return }
        receiptsDirty = false
        writer.saveReceipts(receipts)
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
