import CryptoKit
import Foundation
import WebKit
import FileManagerCore

/// Filter lists compiled into WebKit content rules, plus the page rules and host lists kept in memory.
/// Compiled lists live in WebKit's rule-list store under content-derived identifiers, one set per kind
/// (ads, trackers and malware requests; generic and site element hiding), so each tab installs only the
/// kinds its settings allow and a personal change recompiles only the kind it touches.
@MainActor final class BrowserShield: ObservableObject {
    enum Phase: Equatable {
        case idle, loading
        case compiling(done: Int, total: Int)
        case ready
        case failed(String)
    }

    struct InstalledList {
        let identifier: String
        let kind: ShieldChunkKind
        let list: WKContentRuleList
    }

    @Published var phase = Phase.idle
    @Published var statistics: ShieldStatistics?
    @Published var updating = false
    /// Only these entries may still publish in the current update; a user reset/remove relinquishes its entry.
    var activeListUpdateIDs: Set<String> = []
    /// Windows in this library reserve the URL and one slot before starting a custom list download.
    var pendingCustomListURLs: Set<URL> = []
    /// A personal change is being compiled; tabs waiting for it reload when it is ready.
    @Published var applying = false
    /// Lists whose downloaded copy (or bundled one) cannot be read: they go on with the bundled copy, or without, until they are
    /// downloaded again.
    @Published var damaged: Set<String> = []
    /// The files that were unreadable, never tried a second time.
    var brokenFiles: Set<String> = []
    private var request: (ShieldSettings, ShieldUserCompile)?
    /// The personal list (saved blocks and hidden elements) is being compiled (milliseconds).
    var personalApplying = false
    /// The public suffix list has loaded, so website keys are final.
    var suffixesReady = false
    var catalog: [ShieldListInfo] = []
    /// When the bundled list snapshots were downloaded.
    var bundledDate: Date?
    var suffixes = PublicSuffixList.minimal
    var pageRules: ShieldPageRuleIndex?
    var hosts: ShieldHostIndex?
    var genericIndex: ShieldGenericIndex?
    var lists: [InstalledList] = []
    var essential: WKContentRuleList?
    var personalList: WKContentRuleList?
    var personalKey = ""
    var essentialIdentifier: String?
    /// Which lists the saved page data (`BrowserShield+PageData.swift`) is of.
    var savedKey = ""
    private var waiters: [UUID: (ready: @MainActor (BrowserShield) -> Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
    var configurationKey = ""
    var dataKey = ""
    var currentSources: [Source] = []
    var work: Task<Void, Never>?
    var personalWork: Task<Void, Never>?
    let store: WKContentRuleListStore?
    let volatile: Bool
    private(set) var closed = false
    var volatileRules: [String: WKContentRuleList] = [:]
    var volatileSources: [String: Source] = [:]
    let bundle: URL?
    let directory: URL
    /// The public browser's shield. The private one reads what it has compiled instead of doing it all again
    /// each time the library opens: the lists are the same, and nothing private ever goes the other way.
    static weak var library: BrowserShield?
    /// What the public shield is asked for before a page of its own started it.
    var inputs: (@MainActor () -> (ShieldSettings, ShieldUserCompile))?
    var kindKeys: [ShieldChunkKind: String] = [:]
    /// Called after the installed rule lists change, so open tabs pick them up.
    var onChange: (@MainActor () -> Void)?
    /// Called when a list turned out to be unreadable, so it is downloaded again.
    var onDamage: (@MainActor () -> Void)?

    static let identifierPrefix = "FMShield-"
    static let userPrefix = "FMShieldUser-"

    // WKContentRuleListStore requires a directory even for a nonpersistent WKWebsiteDataStore.
    // It can leave a compiled private rule there if iPadOS kills the app mid-compile.
    // Sweep only this app's exactly-named scratch directories once, before any are opened in this process.
    private static let scratchPrefix = "VaultBrowserRules-"
    private static let sweptScratch: Void = removeAbandonedScratch(in: FileManager.default.temporaryDirectory)

    static func removeAbandonedScratch(in parent: URL) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let files = FileManager.default
        guard let children = try? files.contentsOfDirectory(at: parent, includingPropertiesForKeys: keys, options: .skipsHiddenFiles) else { return }
        for child in children {
            let name = child.lastPathComponent
            guard name.hasPrefix(scratchPrefix), let id = UUID(uuidString: String(name.dropFirst(scratchPrefix.count))),
                  name == scratchPrefix + id.uuidString,
                  let facts = try? child.resourceValues(forKeys: Set(keys)), facts.isDirectory == true, facts.isSymbolicLink != true else { continue }
            try? files.removeItem(at: child)
        }
    }

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("Shield", isDirectory: true),
         bundle: URL? = Bundle.main.url(forResource: "manifest", withExtension: "json")?.deletingLastPathComponent(),
         store: WKContentRuleListStore? = .default(), volatile: Bool = false) {
        self.volatile = volatile
        self.bundle = bundle
        _ = Self.sweptScratch
        if volatile {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(Self.scratchPrefix + UUID().uuidString, isDirectory: true)
            self.directory = scratch
            // Apply complete data protection before WebKit can create a file, and fail closed if unavailable.
            do {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                self.store = WKContentRuleListStore(url: scratch)
            } catch { self.store = nil }
        } else {
            self.directory = directory
            self.store = store
        }
        loadCatalog()
    }

    func closePrivateRules() {
        guard volatile, !closed else { return }
        closed = true
        work?.cancel()
        personalWork?.cancel()
        onChange = nil; onDamage = nil
        volatileRules.removeAll()
        volatileSources.removeAll()
        pendingCustomListURLs.removeAll()
        lists = []; currentSources = []; pageRules = nil; hosts = nil; genericIndex = nil
        essential = nil; personalList = nil
        let pending = waiters; waiters.removeAll()
        for waiter in pending.values { waiter.continuation.resume() }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Catalog

    private struct Manifest: Decodable {
        struct Entry: Decodable { let id, title, summary, category, url, file, version, sha256: String; let `default`: Bool; let bytes: Int }
        struct Suffixes: Decodable { let file: String }
        let generated: String?
        let lists: [Entry]
        let suffixes: Suffixes
    }

    private func loadCatalog() {
        guard let bundle, let data = try? BoundedIO.read(bundle.appendingPathComponent("manifest.json"), limit: 1_048_576),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { suffixesReady = true; return }
        bundledDate = manifest.generated.flatMap { try? Date($0, strategy: .iso8601) }
        catalog = manifest.lists.compactMap { entry in
            // Without a file of its own a list is downloaded the first time it is used.
            guard entry.file.isEmpty || (try? PathPolicy.filename(entry.file)) != nil else { return nil }
            return ShieldListInfo(id: entry.id, title: entry.title, summary: entry.summary, category: entry.category, enabledByDefault: entry.default,
                                  url: URL(string: entry.url), bundledFile: entry.file.isEmpty ? nil : entry.file, bundledVersion: entry.version, bundledSHA: entry.sha256, custom: false)
        }
        let suffixFile = bundle.appendingPathComponent(manifest.suffixes.file)
        Task.detached(priority: .userInitiated) {
            let list = (try? BoundedIO.read(suffixFile, limit: 4 * 1_048_576)).map { PublicSuffixList(text: String(decoding: $0, as: UTF8.self)) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let list { suffixes = list }
                suffixesReady = true
                notifyWaiters()
            }
        }
    }

    func lists(_ settings: ShieldSettings) -> [ShieldListInfo] {
        catalog + settings.custom.map { list in
            ShieldListInfo(id: list.id, title: list.title, summary: list.url.host ?? list.url.absoluteString, category: "custom", enabledByDefault: true,
                           url: list.url, bundledFile: nil, bundledVersion: "", bundledSHA: "", custom: true)
        }
    }

    // MARK: Lookups

    func site(_ host: String) -> String { suffixes.site(host) }
    func pageRules(for host: String) -> ShieldPageRules { pageRules?.rules(for: host, sites: suffixes) ?? ShieldPageRules() }
    func isListed(_ host: String) -> Bool { hosts?.isListed(host) ?? false }
    func genericSelectors(for names: [String], host: String) -> [String] { genericIndex?.selectors(for: names, host: host) ?? [] }
    func blocksPopup(_ url: URL, opener: String) -> Bool { hosts?.blocksPopup(url, openerHost: opener) ?? false }

    /// The compiled lists (or the small essential list while they compile), by kind.
    var installableLists: [InstalledList] {
        if !lists.isEmpty { return lists }
        if let essential { return [InstalledList(identifier: "essential", kind: .network(.ads), list: essential)] }
        return []
    }

    /// Lists a new page can use right away: none to wait for, or rules (at least the essential list) installed,
    /// and final website keys.
    var usable: Bool {
        guard suffixesReady else { return false }
        switch phase {
        case .loading: return false
        case .compiling: return essential != nil || !lists.isEmpty
        case .idle, .ready, .failed: return true
        }
    }

    /// Waits (bounded) until rules can be installed, so a page that loads during startup is still filtered.
    func ready(within seconds: Double) async { await wait(within: seconds) { $0.usable } }

    /// Waits (bounded) for the public suffix list, so a page's website settings are found from the first load.
    func waitForSuffixes(within seconds: Double) async { await wait(within: seconds) { $0.suffixesReady } }

    func wait(within seconds: Double, until ready: @escaping @MainActor (BrowserShield) -> Bool) async {
        guard !closed, !Task.isCancelled, !ready(self) else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.waiters.removeValue(forKey: id)?.continuation.resume()
        }
        await withTaskCancellationHandler {
            guard !Task.isCancelled, !closed else { return }
            await withCheckedContinuation { waiters[id] = (ready, $0) }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.continuation.resume() }
        }
        timeout.cancel()
    }

    func notifyWaiters() {
        for (id, waiter) in waiters where waiter.ready(self) {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    // MARK: Preparing lists

    struct Source: Sendable, Equatable {
        let id: String
        let file: URL?
        let text: String?
        let sha: String
        let group: ShieldListGroup
        /// Its `sha` was taken when it was written here, so a copy that changed on the disk is found out.
        var downloaded = false
        /// May use `trusted-` scriptlets: uBlock Origin's own lists and the person's filters.
        var trusted: Bool { id.hasPrefix("ublock-") || id == "my-filters" }
    }

    func sources(_ settings: ShieldSettings) -> [Source] {
        var output: [Source] = []
        // The public browser's downloaded copies of the catalog's lists serve the private one too.
        let shared = volatile ? Self.library.flatMap { library in library.inputs.map { library.sources($0().0) } } ?? [] : []
        for list in lists(settings) where settings.isEnabled(list) {
            let state = settings.lists[list.id]
            let downloaded = directory.appendingPathComponent("Lists", isDirectory: true).appendingPathComponent(list.id + ".txt")
            if volatile, let source = volatileSources[list.id] ?? (list.custom ? nil : shared.first { $0.id == list.id && isWhole($0.file) }) {
                output.append(source)
            } else if !volatile, let sha = state?.sha256, isWhole(downloaded), FileManager.default.fileExists(atPath: downloaded.path) {
                output.append(Source(id: list.id, file: downloaded, text: nil, sha: sha, group: list.group, downloaded: true))
            } else if let file = list.bundledFile, let bundle, isWhole(bundle.appendingPathComponent(file)) {
                output.append(Source(id: list.id, file: bundle.appendingPathComponent(file), text: nil, sha: list.bundledSHA, group: list.group))
            }
        }
        let mine = settings.myFilters.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mine.isEmpty { output.append(Source(id: "my-filters", file: nil, text: mine, sha: Self.key([mine]), group: .ads)) }
        return output
    }

    private func isWhole(_ file: URL?) -> Bool { file.map { !brokenFiles.contains($0.path) } ?? true }

    static func key(_ parts: [String]) -> String {
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        return digest.prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    struct Plan: Sendable {
        let sources: [Source]
        let key: String
        let dataKey: String
        /// The cache key of each kind's lists.
        let kindKeys: [ShieldChunkKind: String]
        let user: ShieldUserCompile
    }

    /// Loads the configured lists: reuses compiled lists from WebKit's store when their inputs are unchanged,
    /// otherwise compiles the missing kinds in the background while the current lists stay installed.
    /// Returns true when tabs must wait for a compile to see the change. Safe to call repeatedly.
    @discardableResult
    func prepare(_ settings: ShieldSettings, user: ShieldUserCompile = ShieldUserCompile()) -> Bool {
        guard !closed else { return false }
        let sources = sources(settings)
        let base = Self.baseKey(sources)
        let networkKey = Self.key([base, "user"] + user.exceptions)
        let cosmeticKey = Self.key([base, "shown"] + user.shown.sorted { $0.key < $1.key }.map { $0.key + "\u{1F}" + $0.value })
        var kindKeys: [ShieldChunkKind: String] = [:]
        for kind in ShieldChunkKind.all { kindKeys[kind] = kind.isNetwork ? networkKey : cosmeticKey }
        let key = base + networkKey + cosmeticKey
        guard key != configurationKey || phase == .idle || isFailed else { return false }
        configurationKey = key
        currentSources = sources
        request = (settings, user)
        work?.cancel()
        if essential == nil { compileEssential() }
        guard !sources.isEmpty else {
            pageRules = nil; hosts = nil; genericIndex = nil; lists = []; statistics = nil; dataKey = base
            phase = .ready; applying = false
            onChange?()
            notifyWaiters()
            return false
        }
        let personalOnly = dataKey == base && !lists.isEmpty
        if personalOnly { applying = true } else { phase = .loading }
        let plan = Plan(sources: sources, key: key, dataKey: base, kindKeys: kindKeys, user: user)
        work = Task { [weak self] in await self?.load(plan, reuseData: personalOnly) }
        return true
    }

    /// Enabled lists that have no copy yet, neither bundled nor downloaded, or one that cannot be read.
    func missingLists(_ settings: ShieldSettings) -> Set<String> {
        let present = Set(sources(settings).map(\.id))
        return Set(lists(settings).filter { settings.isEnabled($0) && $0.url != nil && (!present.contains($0.id) || damaged.contains($0.id)) }.map(\.id))
    }

    var isFailed: Bool { if case .failed = phase { return true }; return false }

    func identifierPrefix(_ kind: ShieldChunkKind, _ plan: Plan) -> String {
        Self.identifierPrefix + (plan.kindKeys[kind] ?? "") + "-" + kind.code + "-"
    }

    func load(_ plan: Plan, reuseData: Bool) async {
        var reuseData = reuseData
        let available = await availableIdentifiers()
        var found: [InstalledList] = [], missing = Set<ShieldChunkKind>()
        var kinds = ShieldChunkKind.all
        if volatile, let library = Self.library, await library.compiled(plan.dataKey) {
            guard !Task.isCancelled, configurationKey == plan.key else { return }
            pageRules = library.pageRules; hosts = library.hosts; genericIndex = library.genericIndex; statistics = library.statistics
            reuseData = true
            kinds = kinds.filter { plan.kindKeys[$0] != library.kindKeys[$0] }
            found = library.lists.filter { !kinds.contains($0.kind) }
        }
        // Reuse each kind whose lists WebKit already compiled (identifiers end in index-count).
        for kind in kinds {
            let prefix = identifierPrefix(kind, plan)
            let cached = available.filter { $0.hasPrefix(prefix) && !$0.hasSuffix("-Probe") }.sorted()
            let total = cached.first.flatMap { Int($0.split(separator: "-").last ?? "") } ?? 0
            guard total > 0, total == cached.count else { missing.insert(kind); continue }
            var kindLists: [InstalledList] = []
            for identifier in cached {
                guard let list = await lookUp(identifier) else { break }
                kindLists.append(InstalledList(identifier: identifier, kind: kind, list: list))
            }
            if kindLists.count == cached.count { found += kindLists } else { missing.insert(kind) }
        }
        guard !Task.isCancelled, configurationKey == plan.key else { return }
        do {
            var data: ShieldPageData?
            if !missing.isEmpty {
                let compiled = try await Self.compile(plan.sources, emit: true)
                guard !Task.isCancelled, configurationKey == plan.key else { return }
                data = ShieldPageData(compiled)
                let needsSelectors = missing.contains(.genericCosmetic) || missing.contains(.specificCosmetic)
                let invalid = needsSelectors ? await invalidSelectors(compiled.cosmeticSelectors) : []
                let user = plan.user, kinds = missing
                let emitted = try await BackgroundWork.run {
                    try compiled.checkedContentRuleChunks(invalidSelectors: invalid, userExceptions: user.exceptions, shown: user.shown, kinds: kinds)
                }
                guard !Task.isCancelled, configurationKey == plan.key else { return }
                // A kind with nothing in it still gets a (never-matching) list, so it is cached like the others
                // instead of sending every launch through a full compile.
                var chunks = emitted
                for kind in ShieldChunkKind.all where missing.contains(kind) && !chunks.contains(where: { $0.kind == kind }) {
                    chunks.append(ShieldRuleChunk(kind: kind, rules: [ShieldRuleChunk.placeholderRule]))
                }
                let counts = Dictionary(grouping: chunks, by: \.kind).mapValues(\.count)
                var index: [ShieldChunkKind: Int] = [:]
                for (position, chunk) in chunks.enumerated() {
                    if !reuseData { phase = .compiling(done: position, total: chunks.count); notifyWaiters() }
                    let number = (index[chunk.kind] ?? 0) + 1
                    index[chunk.kind] = number
                    let identifier = identifierPrefix(chunk.kind, plan) + String(format: "%02d", number) + "-" + String(counts[chunk.kind] ?? 1)
                    let list = try await compileResilient(identifier, chunk.rules)
                    guard !Task.isCancelled, configurationKey == plan.key else { return }
                    found.append(InstalledList(identifier: identifier, kind: chunk.kind, list: list))
                }
            } else if !reuseData {
                // The usual start: nothing changed, so no list is read.
                data = await savedPageData(plan.dataKey)
                let known = data != nil
                if data == nil { data = ShieldPageData(try await Self.compile(plan.sources, emit: false)) }
                guard !Task.isCancelled, configurationKey == plan.key else { return }
                if known { savedKey = plan.dataKey }
            }
            if let data, !reuseData || pageRules == nil {
                pageRules = data.pageRules; hosts = data.hosts; genericIndex = data.genericIndex; statistics = data.statistics
                savePageData(data, key: plan.dataKey)
            }
            dataKey = plan.dataKey; kindKeys = plan.kindKeys
            lists = found.sorted { $0.identifier < $1.identifier }
            phase = .ready
            applying = false
            onChange?()
            notifyWaiters()
            let current = Set(lists.map(\.identifier)).union(essentialIdentifier.map { [$0] } ?? [])
            for stale in available where stale.hasPrefix(Self.identifierPrefix) && !current.contains(stale) { await remove(stale) }
        } catch let unreadable as UnreadableLists {
            guard !Task.isCancelled, configurationKey == plan.key, let (settings, user) = request else { return }
            // Without those copies: never without the other lists.
            for source in unreadable.sources {
                if let file = source.file { brokenFiles.insert(file.path) }
                damaged.insert(source.id)
            }
            configurationKey = ""
            prepare(settings, user: user)
            onDamage?()
        } catch is CancellationError {
            if configurationKey == plan.key, !Task.isCancelled { phase = .failed("The filter lists could not be loaded."); applying = false; notifyWaiters() }
        } catch {
            guard configurationKey == plan.key else { return }
            phase = .failed("Filter lists could not be compiled: " + error.localizedDescription)
            applying = false
            onChange?()
            notifyWaiters()
        }
    }

    /// Whether these very lists are compiled here (starting it when they are what this shield uses too).
    func compiled(_ data: String) async -> Bool {
        if dataKey != data || phase != .ready {
            guard let (settings, user) = inputs?(), Self.baseKey(sources(settings)) == data else { return false }
            prepare(settings, user: user)
            await wait(within: 120) { shield in if case .failed = shield.phase { return true }; return shield.phase == .ready }
        }
        return dataKey == data && phase == .ready && !lists.isEmpty
    }

    static func baseKey(_ sources: [Source]) -> String {
        key(["v\(ShieldFilterCompiler.version)"] + sources.map { $0.id + ":" + $0.sha + ":" + $0.group.rawValue })
    }
}
