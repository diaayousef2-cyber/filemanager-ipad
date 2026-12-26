import Observation
import SwiftUI
import WebKit
import FileManagerCore

/// The pages of one browser saved to be read without a network. Adding answers at once; the saving goes on behind it,
/// one page after another. The list is written when it changes, a page once, the place of reading when it is left.
/// The private browser's list lies sealed in its library and closes with it.
@MainActor @Observable final class ReadingList {
    private(set) var shelf = ReadingShelf()
    /// How far the saving of a page is, 0…1. Nothing for a page that rests.
    private(set) var progress: [UUID: Double] = [:]
    private(set) var ready = false
    /// Why the list could not be opened. It is then left as it is on the disk.
    private(set) var problem: String?
    /// A failed catalog write or cleanup can be retried without closing the list.
    private(set) var saveProblem: String?
    /// A search only needs repeating when membership or searchable content changes, never on progress ticks.
    private(set) var searchRevision: UInt64 = 0
    /// Just deleted, while Undo still brings it back.
    private(set) var removed: [ReadingShelf.Removed] = []

    @ObservationIgnored private weak var model: BrowserModel?
    @ObservationIgnored private let store: any ReadingStore
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var dirty = false
    /// Tombstones in the last *successful* catalog write, not merely the in-memory shelf.
    @ObservationIgnored private var durableDiscarded: Set<UUID> = []
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored private var textCacheGeneration: UInt64 = 0
    @ObservationIgnored private var written: Data?
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var runner: Task<Void, Never>?
    /// Publication must finish together with its catalog update. Closing need not wait for a website.
    @ObservationIgnored private var publishing: Task<Void, Error>?
    @ObservationIgnored private var publishingID: UUID?
    @ObservationIgnored private var editions: [UUID: UInt64] = [:]
    @ObservationIgnored private var undoTimer: Task<Void, Never>?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var closed = false
    /// Open pages tell here how far they are read.
    @ObservationIgnored private var readers: [UUID: (entry: UUID, position: () -> Double?)] = [:]
    @ObservationIgnored private var places: [UUID: Double] = [:]
    @ObservationIgnored private let thumbnails = NSCache<NSUUID, UIImage>()
    @ObservationIgnored private var texts: [UUID: String] = [:]
    @ObservationIgnored private var textBytes = 0
    private static let textBudget = DeviceBudget.bytes(8, 32)

    private struct Job {
        let id: UUID, url: URL, session: UUID
        /// Only this tab, in this profile, may supply a live document. Queued jobs hold no page bytes.
        let tab: UUID?
    }

    init(model: BrowserModel, store: any ReadingStore) {
        self.model = model; self.store = store
        thumbnails.totalCostLimit = DeviceBudget.bytes(4, 16)
    }

    // MARK: Opening the list

    func prepare() async {
        guard !ready, problem == nil, !closing, !closed else { return }
        if let loading { await loading.value; return }
        let task = Task { await load() }
        loading = task
        await task.value
        loading = nil
    }
    func retry() { problem = nil; Task { await prepare() } }

    private func load() async {
        do {
            let (data, damaged) = try await store.list()
            var next = ReadingShelf(), changed = damaged
            if let data {
                do { next = try await BackgroundWork.run { try JSONDecoder().decode(ReadingShelf.self, from: data) } }
                catch is DecodingError { try await store.setListAside(); changed = true }
            }
            let pages = try await store.pages()
            // Undo from a previous process is over. Defer physical cleanup until the catalog opens:
            // a disk error removing one old packet must not hide the remaining reading list.
            let gone = next.discarded
            // Pages the list does not know, or does not know to be saved: it was damaged, or a page was saved and the list was not.
            let strangers = pages.subtracting(next.entries.filter(\.saved).map(\.id)).subtracting(gone)
            if !strangers.isEmpty { next.adopt(try await store.entries(of: strangers)); changed = true }
            for entry in next.entries {
                if entry.saved, !pages.contains(entry.id) {
                    changed = next.update(entry.id) { $0.kind = nil; $0.bytes = 0; $0.pictured = false; $0.failure = "The saved copy is missing." } || changed
                } else if !entry.saved, entry.failure == nil {
                    changed = next.update(entry.id) { $0.failure = "Saving was interrupted." } || changed
                }
            }
            guard !closing, !closed else { return }
            shelf = next; ready = true; written = data; durableDiscarded = gone
            searchRevision &+= 1
            if changed { write() }
            startCleanup()
        } catch {
            guard !closed, !Task.isCancelled else { return }
            problem = "It is left as it is. " + error.localizedDescription
        }
    }

    private func write() {
        guard !closed else { return }
        dirty = true
        guard writing == nil else { return }
        // The app may be on its way to the background: the write finishes first.
        let assertion = UIApplication.shared.beginBackgroundTask(withName: "Reading List")
        writing = Task {
            while dirty, !closed {
                dirty = false
                let now = shelf
                do {
                    let data = try await BackgroundWork.run { () throws -> Data in
                        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                        return try encoder.encode(now)
                    }
                    if data != written { try await store.saveList(data); written = data }
                    guard !closed else { break }
                    durableDiscarded = now.discarded
                    saveProblem = nil
                    startCleanup()
                } catch {
                    // Keep both the previous on-disk catalog and every packet it still references.
                    // An explicit retry (or the next change) tries again; do not spin on a full disk.
                    if !closed { dirty = true; saveProblem = "The reading list could not be saved. " + error.localizedDescription }
                    break
                }
            }
            writing = nil
            if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
        }
    }

    func retryPendingSave() {
        guard ready, !closing, !closed else { return }
        if dirty { write() } else { startCleanup() }
    }

    // MARK: Adding

    /// `tab`: where the page is open. It is then taken from there, with the sign-in it has, and not loaded again.
    func add(_ url: URL, title: String, tab: UUID? = nil, session: UUID, accepted: @escaping @MainActor () -> Void = {}) {
        guard let model, model.browsingAvailable, BrowserModel.allowed(url), !closing, !closed else { return }
        Task {
            await prepare()
            guard ready, !closing, !closed else { if let problem { model.told.error = "The reading list could not be opened. " + problem }; return }
            guard model.browsingAvailable, model.profile(session) != nil else { return }
            do {
                let entry = try shelf.add(address: url.absoluteString, title: title)
                searchRevision &+= 1
                write()
                accepted()
                if !entry.saved && progress[entry.id] == nil { start(Job(id: entry.id, url: url, session: session, tab: tab)) }
            } catch { model.told.error = error.localizedDescription }
        }
    }

    /// Saves a page again, from an open tab when there is one.
    func save(_ id: UUID, session: UUID) {
        guard let model, model.browsingAvailable, !closing, !closed, let entry = shelf[id], progress[id] == nil, let url = URL(string: entry.address) else { return }
        let tab = model.family.lazy.compactMap { browser in
            browser.sessions.first(where: { $0.id == session })?.tabs.first { browser.views[$0.id]?.url == url }?.id
        }.first
        start(Job(id: id, url: url, session: session, tab: tab))
    }

    func sourceView(for url: URL, tab: UUID?, session: UUID) -> WKWebView? {
        guard let tab, let owner = model?.family.first(where: { $0.views[tab] != nil }),
              let (index, _) = owner.tabLocation(tab), owner.sessions[index].id == session,
              let view = owner.views[tab], view.url == url, !view.isLoading else { return nil }
        return view
    }

    private func start(_ job: Job) {
        progress[job.id] = 0.03
        if shelf.update(job.id, { $0.failure = nil }) { write() }
        queue.append(job)
        guard runner == nil else { return }
        runner = Task {
            while !queue.isEmpty, !closing, !closed {
                let job = queue.removeFirst()
                await run(job)
                progress[job.id] = nil
            }
            runner = nil
        }
    }

    private func run(_ job: Job) async {
        do {
            guard let model, model.browsingAvailable, shelf[job.id] != nil else { return }
            func reached(_ value: Double) { if progress[job.id] != nil, !closed { progress[job.id] = max(progress[job.id] ?? 0, value) } }
            var capture: ReadingCapture?
            if let tab = job.tab, let view = sourceView(for: job.url, tab: tab, session: job.session),
               let owner = model.family.first(where: { $0.views[tab] === view }), let stamp = owner.documentStamp(for: tab) {
                let candidate = try? await ReadingCapture.take(from: view, url: job.url)
                // A navigation (including a same-URL reload) must not save a different document under this label.
                if owner.holds(stamp), !view.isLoading { capture = candidate }
            }
            try Task.checkCancellation()
            if capture == nil {
                let visit = PageVisit(page: job.url, session: job.session, userAgent: nil, privately: model.privateLibrary, height: nil)
                capture = try await PageVisitor.hold(visit, in: model, progress: { reached(0.05 + $0 * 0.5) }) { try await ReadingCapture.take(from: $0, url: job.url, patient: true) }
            }
            guard model.browsingAvailable, model.profile(job.session) != nil else { throw FMError.locked }
            guard let capture else { throw FMError.invalidData }
            reached(0.6)
            let pictures = try await ReadingPictureFetch.fetch(capture.pictures, page: capture.address, session: job.session, in: model) { reached(0.6 + $0 * 0.3) }
            guard let entry = shelf[job.id], !closed else { return }
            let packet = try await BackgroundWork.run(priority: .utility) { try capture.packet(for: entry, pictures: pictures) }
            reached(0.95)
            try Task.checkCancellation()
            guard model.browsingAvailable, model.profile(job.session) != nil else { throw FMError.locked }
            try await publish(packet)
        } catch {
            guard !closed, !Task.isCancelled, !(error is CancellationError) else { return }
            // The session it belonged to is gone (Incognito was ended).
            let reason = (error as? FMError) == .locked ? "The session it was opened in is closed." : error.localizedDescription
            if shelf.update(job.id, { $0.failure = ReadingShelf.line(reason, 300) }) { write() }
        }
    }

    /// Keep a publication and its matching catalog change together if lock starts during the write.
    /// A synchronous teardown can clear all volatile state; an empty shelf then is NOT a deletion.
    func publish(_ packet: ReadingPacket) async throws {
        let id = packet.entry.id
        while let pending = publishing { _ = try? await pending.value }
        guard !closing, !closed, shelf[id] != nil else { return }
        editions[id, default: 0] &+= 1
        let task = Task {
            defer { publishing = nil; publishingID = nil }
            try await store.publish(packet)
            guard !closed else { return }
            thumbnails.removeObject(forKey: id as NSUUID); forgetText(id)
            if shelf[id] == nil {
                if !shelf.discarded.contains(id) { try await store.remove([id]) }
                return
            }
            searchRevision &+= 1
            if shelf.update(id, { now in
                var new = packet.entry
                new.added = now.added; new.read = now.read; new.position = now.position
                now = new
            }) { write() }
        }
        publishing = task; publishingID = id
        try await task.value
    }

    // MARK: Changing

    func mark(_ ids: Set<UUID>, read: Bool) {
        var changed = false
        for id in ids { changed = shelf.update(id) { $0.read = read; if !read, $0.position > 0.97 { $0.position = 0 } } || changed }
        if changed { write() }
    }

    func delete(_ ids: Set<UUID>) {
        guard !closing, !closed, shelf.entries.contains(where: { ids.contains($0.id) }) else { return }
        finishDeleting()
        let gone = shelf.remove(ids)
        guard !gone.isEmpty else { return }
        for job in queue where ids.contains(job.id) { progress[job.id] = nil }
        queue.removeAll { ids.contains($0.id) }
        removed = gone
        searchRevision &+= 1
        write()
        undoTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.finishDeleting() }
        }
    }
    func undoDelete() {
        guard !removed.isEmpty, !closing, !closed else { return }
        searchRevision &+= 1
        undoTimer?.cancel(); undoTimer = nil
        shelf.restore(removed); removed = []
        for entry in shelf.entries where !entry.saved && entry.failure == nil && progress[entry.id] == nil { shelf.update(entry.id) { $0.failure = "Saving was interrupted." } }
        write()
    }
    /// Expire the UI offer now. Physical removal waits for proof on disk that the page was deleted.
    func finishDeleting() {
        undoTimer?.cancel(); undoTimer = nil; removed = []
        startCleanup()
    }
    private var toClean: Set<UUID> {
        durableDiscarded.intersection(shelf.discarded).subtracting(removed.map(\.entry.id))
    }
    private func startCleanup() {
        guard !closing, !closed, cleanup == nil, !toClean.isEmpty else { return }
        cleanup = Task {
            defer { cleanup = nil }
            while !closed, !closing {
                let gone = toClean
                guard !gone.isEmpty else { return }
                do {
                    try await store.remove(gone)
                } catch {
                    if !closed { saveProblem = "Some deleted pages could not be removed from storage. " + error.localizedDescription }
                    return
                }
                guard !closed else { return }
                shelf.forget(gone)
                for id in gone { thumbnails.removeObject(forKey: id as NSUUID); forgetText(id); editions[id] = nil }
                write()
            }
        }
    }

    // MARK: Reading

    func file(_ id: UUID, _ name: String) async throws -> Data { try await store.file(id, name) }

    /// Read one published edition, not an old body with a replacement's searchable text.
    /// Unrelated catalog edits do not invalidate this read. At most one retry, never a polling loop.
    func document(_ id: UUID, stillWanted: @MainActor () -> Bool) async throws -> (ReadingEntry, Data, String) {
        for _ in 0..<2 {
            if publishingID == id { _ = try? await publishing?.value }
            try Task.checkCancellation()
            guard !closing, !closed, stillWanted(), let entry = shelf[id], entry.saved else { throw CancellationError() }
            let edition = editions[id]
            let body = try await file(id, ReadingPacket.bodyFile)
            try Task.checkCancellation()
            guard !closing, !closed, stillWanted(), shelf[id]?.saved == true else { throw CancellationError() }
            guard editions[id] == edition, publishingID != id else { continue }
            let data = try await file(id, ReadingPacket.textFile)
            try Task.checkCancellation()
            guard !closing, !closed, stillWanted(), shelf[id]?.saved == true else { throw CancellationError() }
            if editions[id] == edition, publishingID != id { return (entry, body, String(decoding: data, as: UTF8.self)) }
        }
        throw FMError.unsupported("This saved page is being updated. Try opening it again.")
    }

    func opened(_ entry: UUID, in reader: UUID, position: @escaping () -> Double?) { readers[reader] = (entry, position) }
    /// The place is read at once, for the page is going; the list changes a moment later, for SwiftUI may be taking the page
    /// away in the middle of an update.
    func left(_ reader: UUID) {
        guard let open = readers.removeValue(forKey: reader), let position = open.position() else { return }
        places[reader] = position
        Task { if shelf.stop(open.entry, at: position) { write() } }
    }
    /// Where a page starts: its tab may have shown it before.
    func place(of article: ReaderArticle) -> Double { places[article.id] ?? article.position }
    private func note(_ reader: UUID) {
        guard let open = readers[reader], let position = open.position() else { return }
        places[reader] = position
        if shelf.stop(open.entry, at: position) { write() }
    }
    /// The app or the browser is being left with pages open.
    func notePositions() { for reader in readers.keys { note(reader) } }

    func thumbnail(_ id: UUID) async -> UIImage? {
        if let known = thumbnails.object(forKey: id as NSUUID) { return known }
        guard let data = try? await store.file(id, ReadingPacket.thumbnailFile), let image = await UIImage(data: data)?.byPreparingForDisplay(), !closed else { return nil }
        thumbnails.setObject(image, forKey: id as NSUUID, cost: Int(image.size.width * image.scale * image.size.height * image.scale) * 4)
        return image
    }

    // MARK: Searching

    /// Pages with every word in their title, website, author or text. The texts are read once and kept while the list shows.
    func search(_ query: String) async -> Set<UUID> {
        let words = SearchWords(query)
        guard !words.isEmpty else { return [] }
        var found = Set<UUID>()
        for entry in shelf.entries {
            let facts = entry.site + " " + entry.byline
            if words.match(entry.title, facts) { found.insert(entry.id); continue }
            guard entry.saved, let text = await text(of: entry.id), !Task.isCancelled else { if Task.isCancelled { return [] }; continue }
            if (try? await BackgroundWork.run { words.match(entry.title, facts + " " + text) }) == true { found.insert(entry.id) }
        }
        return found
    }
    private func text(of id: UUID) async -> String? {
        if let known = texts[id] { return known }
        let generation = textCacheGeneration, revision = searchRevision
        guard let data = try? await store.file(id, ReadingPacket.textFile), !closed, !Task.isCancelled,
              textCacheGeneration == generation, searchRevision == revision else { return nil }
        if let known = texts[id] { return known }
        let text = String(decoding: data, as: UTF8.self)
        let cost = text.utf8.count
        if cost <= Self.textBudget - textBytes { texts[id] = text; textBytes += cost }
        return text
    }
    private func forgetText(_ id: UUID) { if let text = texts.removeValue(forKey: id) { textBytes -= text.utf8.count } }
    func forgetTexts() { textCacheGeneration &+= 1; texts = [:]; textBytes = 0 }

    // MARK: Closing

    /// The library is about to close: nothing new begins, and open pages say where they are.
    func beginClosing() {
        guard !closing, !closed else { return }
        notePositions()
        closing = true
        queue = []; runner?.cancel(); undoTimer?.cancel()
    }
    func finishClosing() async {
        beginClosing()
        _ = try? await publishing?.value
        await cleanup?.value
        await writing?.value
        close()
    }
    func close() {
        closing = true; closed = true; dirty = false
        loading?.cancel(); runner?.cancel(); undoTimer?.cancel()
        queue = []; readers = [:]; places = [:]; progress = [:]; removed = []
        thumbnails.removeAllObjects(); forgetTexts()
        shelf = ReadingShelf(); ready = false; written = nil; durableDiscarded = []; editions = [:]; saveProblem = nil
    }
}
