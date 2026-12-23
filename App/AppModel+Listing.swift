import SwiftUI
import FileManagerCore

/// Reading folders and arranging what they hold. Everything heavy runs off the main actor; only the newest
/// request publishes.
extension AppModel {
    // MARK: Listing

    /// Arranges the listing again (after a manual reorder, or when lengths arrive).
    func rearrange() { updateVisible() }
    /// Re-arranges the listing off the main actor. Only the newest request publishes.
    func updateVisible(debounce: Bool = false) {
        visibilityTask?.cancel()
        let request = UUID(); visibilityID = request
        let sortKey = effectiveSort
        let sourceContext = searchResults == nil ? entriesContext : searchResultsContext
        guard sourceContext == listingContext else {
            // The new directory/search owns the next arrangement. Ignore even an
            // empty result for the old folder: it must not clear today's selection.
            stopReadingLengths(); filtering = false; return
        }
        var source = searchResults ?? entries
        if sortKey == .length { source = withLengths(source) } else { stopReadingLengths() }
        guard !source.isEmpty else {
            listingRevision += 1
            listing = ExplorerListing(context: sourceContext, revision: listingRevision); filtering = false; selection = []; return
        }
        filtering = true
        var filter = itemQuery
        // Everywhere results already match the text; their tokens still apply.
        if searchResults != nil { filter.text = "" }
        let query = filter
        let options = ExplorerArrangement.Options(sort: sortKey, ascending: ascending, grouping: groupByKind ? .kind : .none, order: kindOrder)
        let manual = sortKey == .manual ? manualOrder : [:]
        let input = source
        let token = epoch
        visibilityTask = Task {
            defer { if visibilityID == request { filtering = false } }
            do {
                if debounce { try await Task.sleep(for: .milliseconds(150)) }
                let arranged = try await BackgroundWork.run {
                    let result = try ExplorerArrangement.arrange(input, query: query, options: options, manual: manual) { try Task.checkCancellation() }
                    var index: [String: Int] = [:]
                    index.reserveCapacity(result.items.count)
                    for (position, item) in result.items.enumerated() {
                        if position & 4095 == 4095 { try Task.checkCancellation() }
                        index[item.id] = position
                    }
                    return ExplorerListing(context: sourceContext, items: result.items, sections: result.sections, index: index)
                }
                try Task.checkCancellation()
                guard epoch == token, visibilityID == request, sourceContext == listingContext else { return }
                listingRevision += 1
                var published = arranged; published.revision = listingRevision
                listing = published
                if !selection.isEmpty {
                    let kept = selection.filter { id in published.entry(id).map { selectionWitnesses[id] == ExplorerSelectionWitness($0) } ?? false }
                    if kept.count != selection.count {
                        selection = kept
                        selectionWitnesses = selectionWitnesses.filter { kept.contains($0.key) }
                    }
                }
            } catch is CancellationError {} catch { if token == epoch { notice = error.localizedDescription } }
        }
    }
    /// Fills in known lengths and starts reading the missing ones (four at a time); the listing
    /// is arranged again every two seconds while they arrive, and once at the end.
    private func withLengths(_ source: [ExplorerEntry]) -> [ExplorerEntry] {
        let session = presentationID
        var missing: [ExplorerEntry] = []
        let filled = source.map { entry -> ExplorerEntry in
            guard DurationStore.measurable(entry) else { return entry }
            var copy = entry
            copy.duration = DurationStore.shared.cached(entry, session: session)
            if copy.duration == nil, !DurationStore.shared.attempted(entry, session: session) { missing.append(entry) }
            return copy
        }
        if !missing.isEmpty, durationTask == nil {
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
        return filled
    }
    /// Another folder, another sort or a lock: lengths for the old listing are no longer wanted.
    func stopReadingLengths() { durationTask?.cancel(); durationTask = nil }
    func searchChanged() {
        searchTask?.cancel()
        let request = UUID(); searchRequest = request
        let query = itemQuery
        guard searchEverywhere, !query.isEmpty, destination.explorer else {
            searching = false
            if searchResults != nil { searchResults = nil }
            updateVisible(debounce: true); return
        }
        searching = true
        let token = epoch, privateMode = listsVault, context = listingContext
        searchTask = Task {
            defer { if token == epoch, request == searchRequest { searching = false } }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let results: [ExplorerEntry]
                // Tokens alone (no text) look through every file.
                if privateMode {
                    let items = query.text.isEmpty ? try await vault.allFiles() : try await vault.search(query.text)
                    let ids = items.map(\.id)
                    let locations = try await vault.locations(for: ids)
                    let counts = try await vault.childCounts()
                    results = items.map { item in var entry = Self.entry(item); entry.location = locations[item.id]; entry.childCount = item.folder ? counts[item.id] ?? 0 : nil; return entry }
                } else {
                    let items = query.text.isEmpty ? try await publicStore.allFiles() : try await publicStore.search(query.text)
                    results = items.map { item in var entry = Self.entry(item); entry.location = PublicStore.parent(of: item.path); return entry }
                }
                try Task.checkCancellation()
                guard token == epoch, request == searchRequest, context == listingContext, privateMode == listsVault else { return }
                searchResults = results; updateVisible()
            } catch is CancellationError {} catch {
                if token == epoch, request == searchRequest, context == listingContext { notice = error.localizedDescription }
            }
        }
    }

    func refresh() async {
        loadTask?.cancel()
        stopReadingLengths()
        let requestID = UUID(); refreshID = requestID
        loading = true
        defer { if refreshID == requestID { loading = false } }
        let origin = folderReadOrigin, privateMode = listsVault, folder = vaultFolder, path = publicFolder, collection = destination
        var watched: URL?
        if !privateMode, collection == .files { watched = path.isEmpty ? publicStore.root : try? publicStore.fileURL(path) }
        folderWatcher.watch(watched)
        guard collection.explorer else { return }
        let work = Task<[ExplorerEntry], Error> {
            if privateMode { return try await self.loadVault(collection: collection, folder: folder) }
            return try await self.loadPublic(collection: collection, path: path)
        }
        loadTask = work
        do {
            let loaded = try await work.value
            guard folderReadOrigin == origin else { return }
            // Manual places arrive with the listing, so the folder never shows another order first.
            if sort == .manual, browsingFolder {
                let rankRequest = manualRankRequest
                let ranks = await loadManualOrder(for: loaded)
                guard folderReadOrigin == origin else { return }
                if sort == .manual, manualRankRequest == rankRequest { manualOrder = ranks }
            }
            guard publishDirectoryRows(loaded, from: origin) else { return }
            if searchingEverywhere { searchChanged() }
            if collection == .trash { trashCount = loaded.count }
            else if breadcrumbs.isEmpty { await refreshTrashCount() }
        } catch is CancellationError {} catch { if folderReadOrigin == origin { notice = error.localizedDescription } }
    }
    /// Runs off the main actor: listing and mapping large libraries never blocks the UI.
    private nonisolated func loadPublic(collection: Destination, path: String) async throws -> [ExplorerEntry] {
        switch collection {
        case .files: return try await publicStore.list(path).map { Self.entry($0) }
        case .trash:
            return try await publicStore.trashedItems().map { item in
                ExplorerEntry(id: "trash:" + item.id.uuidString, name: item.name, kind: item.kind, size: item.size, modified: item.date,
                              location: PublicStore.parent(of: item.originalPath), trashedID: item.id, deleted: item.date)
            }
        case .browser: return []
        }
    }
    private nonisolated func loadVault(collection: Destination, folder: UUID?) async throws -> [ExplorerEntry] {
        switch collection {
        case .files:
            let counts = try await vault.childCounts()
            let records = try await vault.list(parent: folder)
            let items = records.map { item in
                var entry = Self.entry(item)
                if item.folder { entry.childCount = counts[item.id] ?? 0 }
                return entry
            }
            guard folder == nil else { return items }
            // The top level also holds the Public folder.
            var mirror = publicMirror
            mirror.childCount = try? await publicStore.names(in: "").count
            return [mirror] + items
        case .trash:
            let items = try await vault.trashedItems()
            let locations = try await vault.locations(for: items.map(\.id))
            // One call for every deleted folder instead of one inventory walk each.
            let totals = try await vault.statistics(of: items.filter(\.folder).map(\.id), includingDeleted: true)
            return items.map { item in
                var entry = Self.entry(item)
                entry.trashedID = item.id; entry.deleted = item.trashed; entry.location = locations[item.id] ?? ""
                if item.folder, let total = totals[item.id] { entry.childCount = total.files + total.folders; entry.size = total.bytes }
                return entry
            }
        case .browser: return []
        }
    }
    /// Counts Recently Deleted for its tile, without listing it.
    func refreshTrashCount() async {
        let token = epoch, privateMode = inVault
        let count: Int?
        if privateMode { count = try? await vault.trashedCount() } else { count = await publicStore.trashedCount() }
        guard token == epoch, privateMode == inVault else { return }
        trashCount = count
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
