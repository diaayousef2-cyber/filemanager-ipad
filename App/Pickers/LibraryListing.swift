import SwiftUI
import FileManagerCore

/// What the file picker shows: a folder of one library, or what a search in all of it finds, filtered and sorted
/// away from the main actor. It never touches what the explorer shows behind the picker.
@MainActor @Observable final class LibraryListing {
    /// The most a search in the whole library shows.
    nonisolated static let limit = 2_000
    private(set) var folders: [ExplorerEntry] = []
    private(set) var items: [ExplorerEntry] = []
    private(set) var loading = true
    /// A search found more than it shows.
    private(set) var truncated = false
    private(set) var failure: String?
    var query = "" { didSet { if oldValue != query { everywhere ? read(debounced: true) : arrange(debounced: true) } } }
    var everywhere = false { didSet { if oldValue != everywhere, !trimmed.isEmpty { read() } } }
    var sort: SortKey { didSet { if oldValue != sort { UserDefaults.standard.set(sort.rawValue, forKey: "pickerSort"); arrange() } } }
    var ascending = true { didSet { if oldValue != ascending { arrange() } } }

    @ObservationIgnored private var entries: [ExplorerEntry] = []
    @ObservationIgnored private var work: Task<Void, Never>?
    let isPrivate: Bool
    private let mode: LibraryFilePicker.Mode
    private let scope: ExplorerPresentationScope
    private let model: AppModel
    // A sort/filter change must never cancel an in-flight search for a different set of rows.
    @ObservationIgnored private var acquiring = false

    init(model: AppModel, mode: LibraryFilePicker.Mode, isPrivate: Bool) {
        self.model = model; self.mode = mode; self.isPrivate = isPrivate; scope = .current(model)
        sort = UserDefaults.standard.string(forKey: "pickerSort").flatMap(SortKey.init(rawValue:)) ?? .name
    }
    var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var searching: Bool { everywhere && !trimmed.isEmpty }
    /// The library the picker was opened for is still the one on screen.
    var valid: Bool { scope.permitsInteraction(in: model) && (!isPrivate || scope.privateSession != nil) }
    var rootName: String { isPrivate ? "Private Library" : model.inVault ? "Public" : "My Files" }

    // MARK: Going around

    func start() { if (entries.isEmpty || loading), failure == nil { read() } }
    func retry() { read() }
    /// A second window can change this setting while the picker is open. Remove the
    /// old rows at once; on hide, leave a now-hidden branch rather than revealing its contents.
    func hiddenPreferenceChanged() {
        guard !isPrivate else { return }
        if !model.showHiddenFiles, let hidden = folders.firstIndex(where: { $0.name.hasPrefix(".") }) {
            folders.removeSubrange(hidden...)
        }
        read(replacing: true)
    }
    /// -1 is the top of the library.
    func go(to index: Int) {
        guard index >= -1, index < folders.count - 1 else { return }
        folders = Array(folders.prefix(index + 1)); query = ""; read(replacing: true)
    }
    func enter(_ folder: ExplorerEntry) {
        guard folder.folder, valid else { return }
        guard searching else { folders.append(folder); query = ""; read(replacing: true); return }
        // A result may lie several levels deep: its real path is built, not a misleading one.
        work?.cancel(); loading = true; acquiring = true
        work = Task {
            do {
                var chain = [folder]
                if let id = folder.vaultID { chain = try await model.vault.ancestors(of: id).map { AppModel.entry($0) } + chain }
                else if let path = folder.publicPath { chain = AppModel.publicChain(path).dropLast() + chain }
                guard !Task.isCancelled, valid else { return }
                folders = chain; everywhere = false; query = ""; read(replacing: true)
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }
    func stop() { work?.cancel(); work = nil; acquiring = false }

    // MARK: Reading

    /// Rows of the last search stay while the next one runs; another folder never shows the names of the one before.
    private func read(replacing: Bool = false, debounced: Bool = false) {
        work?.cancel(); loading = true; failure = nil; acquiring = true
        if replacing { items = []; entries = []; truncated = false }
        let folder = folders.last, text = searching ? trimmed : "", kinds = mode.searchKinds, vault = model.vault, store = model.publicStore
        let session = scope.privateSession, isPrivate = isPrivate, hidden = model.showHiddenFiles
        work = Task {
            do {
                if debounced { try await Task.sleep(for: .milliseconds(180)) }
                guard valid else { throw FMError.locked }
                let (found, more) = isPrivate ? try await Self.privateRows(folder, text, kinds, vault, session) : try await Self.publicRows(folder, text, kinds, store, hidden: hidden)
                try Task.checkCancellation()
                guard valid else { throw FMError.locked }
                acquiring = false; entries = found; truncated = more
                try await sortRows()
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }
    private func arrange(debounced: Bool = false) {
        guard !acquiring, failure == nil, !entries.isEmpty else { return }
        work?.cancel(); loading = true
        work = Task {
            do {
                if debounced { try await Task.sleep(for: .milliseconds(80)) }
                try await sortRows()
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }
    private func sortRows() async throws {
        let entries = entries, mode = mode, query = ItemQuery(text: searching ? "" : trimmed), options = ExplorerArrangement.Options(sort: sort, ascending: ascending)
        let sorted = try await BackgroundWork.run {
            var shown: [ExplorerEntry] = []; shown.reserveCapacity(entries.count)
            for (index, entry) in entries.enumerated() {
                if index & 255 == 0 { try Task.checkCancellation() }
                // Folders are always there to be opened, whatever can be chosen.
                if !entry.inTrash, entry.vaultID != nil || entry.publicPath?.isEmpty == false, entry.folder || mode.allows(entry) { shown.append(entry) }
            }
            return try ExplorerArrangement.arrange(shown, query: query, options: options, checkpoint: { try Task.checkCancellation() }).items
        }
        try Task.checkCancellation()
        guard valid else { throw FMError.locked }
        items = sorted; loading = false
    }
    private func fail(_ error: Error) { acquiring = false; failure = FileJob.message(error); loading = false; items = [] }

    private nonisolated static func privateRows(_ folder: ExplorerEntry?, _ text: String, _ kinds: Set<FileKind>?, _ vault: VaultStore, _ session: UUID?) async throws -> ([ExplorerEntry], Bool) {
        guard let session else { throw FMError.locked }
        if text.isEmpty { return (try rows(await vault.list(parent: folder?.vaultID, session: session)) { AppModel.entry($0) }, false) }
        let found = try await vault.search(text, limit: limit + 1, kinds: kinds), kept = Array(found.prefix(limit)), places = try await vault.locations(for: kept.map(\.id))
        return (try rows(kept) { item in var entry = AppModel.entry(item); entry.location = places[item.id]; return entry }, found.count > limit)
    }
    private nonisolated static func publicRows(_ folder: ExplorerEntry?, _ text: String, _ kinds: Set<FileKind>?, _ store: PublicStore, hidden: Bool) async throws -> ([ExplorerEntry], Bool) {
        if text.isEmpty { return (try rows(await store.list(folder?.publicPath ?? "", hidden: hidden)) { AppModel.entry($0) }, false) }
        let found = try await store.search(text, limit: limit + 1, kinds: kinds, hidden: hidden)
        return (try rows(Array(found.prefix(limit))) { item in var entry = AppModel.entry(item); entry.location = PublicStore.parent(of: item.path); return entry }, found.count > limit)
    }
    private nonisolated static func rows<Item>(_ items: [Item], _ make: (Item) -> ExplorerEntry) throws -> [ExplorerEntry] {
        var rows: [ExplorerEntry] = []; rows.reserveCapacity(items.count)
        for (index, item) in items.enumerated() { if index & 255 == 0 { try Task.checkCancellation() }; rows.append(make(item)) }
        return rows
    }
}
