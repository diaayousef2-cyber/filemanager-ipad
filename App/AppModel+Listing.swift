import Foundation
import FileManagerCore

/// Reading the open place and arranging what it holds. Everything heavy runs off the main actor; only the newest
/// request publishes.
extension AppModel {
    // MARK: Reading

    func refresh() async {
        guard !windowClosed else { return }
        loadTask?.cancel()
        stopReadingLengths()
        let requestID = UUID(); refreshID = requestID
        loading = true
        defer { if refreshID == requestID { loading = false } }
        let origin = folderReadOrigin, place = place
        folderWatcher.watch(destination.explorer ? place.watched : nil)
        guard destination.explorer else { return }
        let work = Task { try await place.load() }
        loadTask = work
        do {
            let rows = try await work.value
            guard !windowClosed, folderReadOrigin == origin else { return }
            // A folder deleted elsewhere can read as an empty one.
            if rows.entries.isEmpty, await place.lost() { return }
            guard !windowClosed, folderReadOrigin == origin else { return }
            // Manual places arrive with the listing, so the place never shows another order first.
            if effectiveSort == .manual {
                let rankRequest = manualRankRequest
                let ranks = await place.ranks(for: rows.entries)
                guard !windowClosed, folderReadOrigin == origin else { return }
                if effectiveSort == .manual, manualRankRequest == rankRequest { manualOrder = ranks }
            }
            entriesArtwork = rows.artwork
            guard publishDirectoryRows(rows.entries, from: origin) else { return }
            if listingFailure != nil { listingFailure = nil }
            if searchingEverywhere { searchChanged() }
            if destination == .trash { trashCount = rows.entries.count }
            else if breadcrumbs.isEmpty, destination == .files { await refreshTrashCount() }
        } catch is CancellationError {} catch {
            guard !windowClosed, folderReadOrigin == origin else { return }
            if await place.lost() { return }
            guard !windowClosed, folderReadOrigin == origin else { return }
            // Rows already on screen stay, with a word about it; otherwise the place itself says why it is empty.
            if entriesContext == origin.context { notice = FileJob.message(error) }
            else { listingFailure = ListingFailure(context: origin.context, message: FileJob.message(error)) }
        }
    }
    /// Counts Recently Deleted for its tile, without listing it.
    func refreshTrashCount() async {
        let token = epoch, privateMode = inVault
        let count: Int?
        if privateMode { count = try? await vault.trashedCount() } else { count = await publicStore.trashedCount() }
        guard !windowClosed, token == epoch, privateMode == inVault, trashCount != count else { return }
        trashCount = count
    }

    // MARK: Arranging

    /// Arranges the listing again (after a manual reorder, or when lengths arrive).
    func rearrange() { updateVisible() }

    /// Everything one arrangement needs, as values.
    private struct Work: Sendable {
        let context: String?
        let source: [ExplorerEntry]
        let artwork: [String: ExplorerEntry]
        let query: ItemQuery
        let options: ExplorerArrangement.Options
        let manual: [String: Int]
        /// The session whose known lengths are filled in, when sorting by them.
        let lengths: UUID?
        let previous: ExplorerListing
        let selection: Set<String>
        let folded: Set<String>
        /// The order of the whole place, when it is known; and whether it may be used (not for what a search in all folders found).
        let whole: WholeOrder?
        let narrows: Bool
    }
    private struct Outcome: Sendable {
        /// Nil when nothing on screen would change.
        var listing: ExplorerListing?
        /// The selected rows that are still the same items; nil when all are.
        var selection: Set<String>?
        var unknownLengths: [ExplorerEntry] = []
        var whole: WholeOrder?
    }
    /// Re-arranges the listing off the main actor. Only the newest request publishes.
    func updateVisible(debounce: Bool = false) {
        guard !windowClosed else { return }
        visibilityTask?.cancel()
        let request = UUID(); visibilityID = request
        let context = searchResults == nil ? entriesContext : searchResultsContext
        guard context == listingContext else {
            // The new directory/search owns the next arrangement. Ignore even an
            // empty result for the old folder: it must not clear today's selection.
            stopReadingLengths(); if filtering { filtering = false }; return
        }
        let source = searchResults ?? entries, sort = effectiveSort
        if sort != .length { stopReadingLengths() }
        guard !source.isEmpty else {
            if filtering { filtering = false }
            if !selection.isEmpty { selection = [] }
            if listing.context != context || !listing.items.isEmpty { publish(ExplorerListing(context: context)) }
            return
        }
        if !filtering { filtering = true }
        var query = itemQuery
        // Everywhere results already match the text; their tokens still apply.
        if searchResults != nil { query.text = "" }
        let look = display, options = ExplorerArrangement.Options(sort: sort, ascending: look.ascending, grouping: look.grouped ? .kind : .none, order: kindOrder)
        let work = Work(context: context, source: source, artwork: searchResults == nil ? entriesArtwork : [:], query: query, options: options,
                        manual: sort == .manual ? manualOrder : [:], lengths: sort == .length ? presentationID : nil,
                        previous: listing, selection: selection, folded: collapsedSections,
                        // Lengths arrive one after another: the order changes with them.
                        whole: wholeOrder?.options == options ? wholeOrder : nil, narrows: searchResults == nil && sort != .length)
        let token = epoch
        visibilityTask = Task {
            defer { if visibilityID == request { filtering = false } }
            do {
                if debounce { try await Task.sleep(for: .milliseconds(120)) }
                let outcome = try await BackgroundWork.run { try Self.arrange(work) }
                guard !windowClosed, epoch == token, visibilityID == request, context == listingContext else { return }
                if let whole = outcome.whole { wholeOrder = whole }
                if let next = outcome.listing { publish(next) }
                // Rows picked while this ran are in neither set and are judged by the next arrangement.
                if let kept = outcome.selection { selection.subtract(work.selection.subtracting(kept)) }
                if !outcome.unknownLengths.isEmpty { readLengths(outcome.unknownLengths) }
            } catch is CancellationError {} catch { if token == epoch { notice = FileJob.message(error) } }
        }
    }
    private func publish(_ next: ExplorerListing) {
        let old = listing
        listingRevision += 1
        var next = next; next.revision = listingRevision
        listing = next
        // Letting go of a hundred thousand rows takes a moment too; it need not be the main actor's.
        if old.items.count > 5_000 { Task.detached(priority: .utility) { withExtendedLifetime(old) {} } }
    }
    private nonisolated static func arrange(_ work: Work) throws -> Outcome {
        var outcome = Outcome()
        var source = work.source
        if let session = work.lengths { outcome.unknownLengths = try DurationStore.known.fill(&source, session: session) }
        let checkpoint = { try Task.checkCancellation() }
        let arranged: Arranged<ExplorerEntry>
        if work.narrows {
            // Sorted once; every letter typed after that only filters.
            let fresh = try work.whole == nil ? ExplorerArrangement.arrange(source, query: ItemQuery(), options: work.options, manual: work.manual, checkpoint: checkpoint) : nil
            let order = fresh?.order ?? work.whole?.order ?? []
            if fresh != nil { outcome.whole = WholeOrder(options: work.options, order: order) }
            if let fresh, work.query.isEmpty { arranged = fresh }
            else { arranged = try ExplorerArrangement.narrow(source, order: order, query: work.query, grouping: work.options.grouping, checkpoint: checkpoint) }
        } else { arranged = try ExplorerArrangement.arrange(source, query: work.query, options: work.options, manual: work.manual, checkpoint: checkpoint) }
        var next = ExplorerListing(context: work.context, items: arranged.items, sections: arranged.sections, artwork: work.artwork)
        next.index.reserveCapacity(next.items.count)
        for (position, item) in next.items.enumerated() {
            if position & 4095 == 4095 { try checkpoint() }
            next.index[item.id] = position
        }
        let previous = work.previous
        if previous.context == next.context {
            // Rows replaced by another file at the same path are not what was selected.
            let kept = work.selection.filter { id in
                guard let old = previous.entry(id), let new = next.entry(id) else { return false }
                return ExplorerSelectionWitness(old) == ExplorerSelectionWitness(new)
            }
            if kept.count != work.selection.count { outcome.selection = kept }
            let change = next.index.count == next.items.count && previous.index.count == previous.items.count
                ? ListingChange.between(previous.state(folded: work.folded), next.state(folded: work.folded)) : nil
            try checkpoint()
            // The same rows once more (a folder event, a refresh without news): nothing to show.
            if change?.isEmpty == true, previous.sections == next.sections, previous.items == next.items, previous.artwork == next.artwork { return outcome }
            next.step = change.map { ExplorerListing.Step(from: previous.revision, folded: work.folded, change: $0) }
        } else if !work.selection.isEmpty { outcome.selection = work.selection.filter { next.index[$0] != nil } }
        outcome.listing = next
        return outcome
    }

    // MARK: Lengths

    /// Reads the missing lengths four at a time; the listing is arranged again every two seconds
    /// while they arrive, and once at the end.
    private func readLengths(_ missing: [ExplorerEntry]) {
        guard durationTask == nil else { return }
        let token = epoch
        durationTask = Task { [weak self] in
            var cursor = 0, lastPublish = ProcessInfo.processInfo.systemUptime
            while cursor < missing.count, !Task.isCancelled {
                guard let owner = self else { return }
                let slice = Array(missing[cursor..<min(missing.count, cursor + 4)])
                cursor += slice.count
                // Four at a time (the thumbnail gate bounds them further); cancelled with this task.
                let readers = slice.map { entry in Task { @MainActor in _ = await DurationStore.shared.duration(for: entry, model: owner) } }
                await withTaskCancellationHandler {
                    for reader in readers { await reader.value }
                } onCancel: { readers.forEach { $0.cancel() } }
                // Publish progress; the running task stays registered, so no second one starts.
                if ProcessInfo.processInfo.systemUptime - lastPublish > 2, !Task.isCancelled, let model = self, token == model.epoch {
                    lastPublish = ProcessInfo.processInfo.systemUptime
                    model.updateVisible()
                }
            }
            guard let model = self, !Task.isCancelled, token == model.epoch else { return }
            model.durationTask = nil
            model.updateVisible()
        }
    }
    /// Another folder, another sort or a lock: lengths for the old listing are no longer wanted.
    func stopReadingLengths() { durationTask?.cancel(); durationTask = nil }

    // MARK: Searching

    func searchChanged() {
        guard !windowClosed else { return }
        searchTask?.cancel()
        let request = UUID(); searchRequest = request
        guard searchingEverywhere, destination.explorer else {
            if searching { searching = false }
            if searchResults != nil { searchResults = nil }
            updateVisible(debounce: true); return
        }
        searching = true
        let token = epoch, privately = listsVault, context = listingContext, query = itemQuery
        searchTask = Task {
            defer { if token == epoch, request == searchRequest { searching = false } }
            do {
                try await Task.sleep(for: .milliseconds(200))
                let results = try await SearchSource.find(query, privately: privately, vault: vault, store: publicStore, hidden: showHiddenFiles)
                try Task.checkCancellation()
                guard token == epoch, request == searchRequest, context == listingContext, privately == listsVault else { return }
                searchResults = results; updateVisible()
            } catch is CancellationError {} catch {
                if token == epoch, request == searchRequest, context == listingContext { notice = FileJob.message(error) }
            }
        }
    }

    // MARK: Entries

    nonisolated static func entry(_ item: FileManagerCore.LibraryItem) -> ExplorerEntry {
        ExplorerEntry(id: item.id.uuidString, name: item.name, kind: item.kind, size: item.size, modified: item.modified, vaultID: item.id,
                      thumbnail: item.thumbnail, annotation: item.annotation, storage: item.folder ? nil : item.storageID, created: item.created, parentID: item.parent, added: item.added)
    }
    nonisolated static func entry(_ item: PublicEntry) -> ExplorerEntry {
        ExplorerEntry(id: item.path, name: item.name, kind: item.kind, size: item.size, modified: item.modified, anchor: item.anchor, publicPath: item.path, publicIdentity: item.identity,
                      thumbnail: item.thumbnail, annotation: item.annotation, childCount: item.childCount, created: item.created, added: item.added)
    }
}
