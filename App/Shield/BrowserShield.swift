import CryptoKit
import Foundation
import WebKit
import FileManagerCore

/// A filter list the shield can use: bundled with the app or added from a URL.
struct ShieldListInfo: Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var summary: String
    var category: String
    var enabledByDefault: Bool
    var url: URL?
    var bundledFile: String?
    var bundledVersion: String
    var bundledSHA: String
    var custom: Bool
    var group: ShieldListGroup { ShieldListGroup(category: category) }
}

/// Per-list choices and the downloaded copy that replaces the bundled snapshot.
struct ShieldListState: Codable, Equatable, Sendable {
    var enabled: Bool?
    var updated: Date?
    var version: String?
    var sha256: String?
    var bytes: Int?
}

struct ShieldCustomList: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var url: URL
}

/// Everything the person chose for the shield. Saved with the browser snapshot; nothing else is written.
struct ShieldSettings: Codable, Equatable, Sendable {
    static let maximumScopes = 2_000
    static let maximumCustomLists = 8
    static let maximumMyFilters = 256 * 1_024

    /// Browser-wide value of every switch; scopes override them.
    var defaults = ShieldScopeSettings.defaults
    /// Website (`example.com`), domain (`=www.example.com`) and page (`www.example.com/path`) settings.
    var scopes: [String: ShieldScopeSettings] = [:]
    var popupRules = PopupRuleBook()
    /// Watch pages for anti-adblock walls.
    var detectWalls = true
    /// When a wall appears, reload with the next anti-adblock method (once each) before asking.
    var autoEscalate = true
    var autoUpdate = true
    var lastUpdate: Date?
    var lists: [String: ShieldListState] = [:]
    var custom: [ShieldCustomList] = []
    /// The person's own filters in uBlock Origin syntax, compiled with the lists.
    var myFilters = ""
    var totalBlocked = 0

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? values.decodeIfPresent(type, forKey: key)) ?? nil }
        defaults = Self.complete(value(ShieldScopeSettings.self, .defaults) ?? .defaults)
        let saved = value([String: ShieldScopeSettings].self, .scopes) ?? [:]
        scopes = Dictionary(uniqueKeysWithValues: saved.filter { ShieldScope(key: $0.key) != nil && !$0.value.isEmpty }.sorted { $0.key < $1.key }
            .prefix(Self.maximumScopes).map { ($0.key, $0.value) })
        popupRules = value(PopupRuleBook.self, .popupRules) ?? PopupRuleBook()
        detectWalls = value(Bool.self, .detectWalls) ?? true
        autoEscalate = value(Bool.self, .autoEscalate) ?? true
        autoUpdate = value(Bool.self, .autoUpdate) ?? true
        lastUpdate = value(Date.self, .lastUpdate)
        lists = value([String: ShieldListState].self, .lists) ?? [:]
        custom = Array((value([ShieldCustomList].self, .custom) ?? []).prefix(Self.maximumCustomLists))
        myFilters = String(decoding: Array((value(String.self, .myFilters) ?? "").utf8.prefix(Self.maximumMyFilters)), as: UTF8.self)
        totalBlocked = max(0, value(Int.self, .totalBlocked) ?? 0)
    }

    /// Browser-wide defaults always set every switch (shields stay on: they are turned off per scope).
    static func complete(_ value: ShieldScopeSettings) -> ShieldScopeSettings {
        let base = ShieldScopeSettings.defaults
        return ShieldScopeSettings(shields: true, popups: value.popups ?? base.popups, ads: value.ads ?? base.ads, trackers: value.trackers ?? base.trackers,
                                   malware: value.malware ?? base.malware, cosmetic: value.cosmetic ?? base.cosmetic, scriptlets: value.scriptlets ?? base.scriptlets,
                                   redirects: value.redirects ?? base.redirects, overlays: value.overlays ?? base.overlays, autoplay: value.autoplay ?? base.autoplay,
                                   antiAdblock: value.antiAdblock ?? base.antiAdblock, stealth: value.stealth ?? base.stealth, cloak: value.cloak ?? base.cloak,
                                   removeWall: value.removeWall ?? base.removeWall)
    }

    func isEnabled(_ list: ShieldListInfo) -> Bool { lists[list.id]?.enabled ?? list.enabledByDefault }
}

/// What the person's choices add to the compiled lists: request allows (network lists) and the
/// selectors shown somewhere (element-hiding lists).
struct ShieldUserCompile: Equatable, Sendable {
    var exceptions: [String] = []
    var shown: [String: String] = [:]
}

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

    @Published private(set) var phase = Phase.idle
    @Published private(set) var statistics: ShieldStatistics?
    @Published private(set) var updating = false
    /// A personal change is being compiled; tabs waiting for it reload when it is ready.
    @Published private(set) var applying = false
    /// The personal list (saved blocks and hidden elements) is being compiled (milliseconds).
    private(set) var personalApplying = false
    /// The public suffix list has loaded, so website keys are final.
    private(set) var suffixesReady = false
    private(set) var catalog: [ShieldListInfo] = []
    /// When the bundled list snapshots were downloaded.
    private(set) var bundledDate: Date?
    private(set) var suffixes = PublicSuffixList.minimal
    private var pageRules: ShieldPageRuleIndex?
    private var hosts: ShieldHostIndex?
    private var genericIndex: ShieldGenericIndex?
    private(set) var lists: [InstalledList] = []
    private(set) var essential: WKContentRuleList?
    private(set) var personalList: WKContentRuleList?
    private var personalKey = ""
    private var essentialIdentifier: String?
    private var waiters: [UUID: (ready: @MainActor (BrowserShield) -> Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var configurationKey = ""
    private var dataKey = ""
    private var currentSources: [Source] = []
    private var work: Task<Void, Never>?
    private var personalWork: Task<Void, Never>?
    private let store: WKContentRuleListStore?
    private let volatile: Bool
    private var volatileRules: [String: WKContentRuleList] = [:]
    private var volatileSources: [String: Source] = [:]
    private let bundle: URL?
    let directory: URL
    /// Called after the installed rule lists change, so open tabs pick them up.
    var onChange: (@MainActor () -> Void)?

    static let identifierPrefix = "FMShield-"
    static let userPrefix = "FMShieldUser-"

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("Shield", isDirectory: true),
         bundle: URL? = Bundle.main.url(forResource: "manifest", withExtension: "json")?.deletingLastPathComponent(),
         store: WKContentRuleListStore? = .default(), volatile: Bool = false) {
        self.volatile = volatile
        self.bundle = bundle
        if volatile {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("VaultBrowserRules-" + UUID().uuidString, isDirectory: true)
            self.directory = scratch
            self.store = WKContentRuleListStore(url: scratch)
        } else {
            self.directory = directory
            self.store = store
        }
        loadCatalog()
    }

    func closePrivateRules() {
        guard volatile else { return }
        work?.cancel()
        personalWork?.cancel()
        onChange = nil
        volatileRules.removeAll()
        volatileSources.removeAll()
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
            guard (try? PathPolicy.filename(entry.file)) != nil else { return nil }
            return ShieldListInfo(id: entry.id, title: entry.title, summary: entry.summary, category: entry.category, enabledByDefault: entry.default,
                                  url: URL(string: entry.url), bundledFile: entry.file, bundledVersion: entry.version, bundledSHA: entry.sha256, custom: false)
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
    func pageRules(for host: String) -> ShieldPageRules { pageRules?.rules(for: host) ?? ShieldPageRules() }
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

    private func wait(within seconds: Double, until ready: @escaping @MainActor (BrowserShield) -> Bool) async {
        guard !ready(self) else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.waiters.removeValue(forKey: id)?.continuation.resume()
        }
        await withCheckedContinuation { waiters[id] = (ready, $0) }
        timeout.cancel()
    }

    private func notifyWaiters() {
        for (id, waiter) in waiters where waiter.ready(self) {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    // MARK: Preparing lists

    private struct Source: Sendable, Equatable {
        let id: String
        let file: URL?
        let text: String?
        let sha: String
        let group: ShieldListGroup
    }

    private func sources(_ settings: ShieldSettings) -> [Source] {
        var output: [Source] = []
        for list in lists(settings) where settings.isEnabled(list) {
            let state = settings.lists[list.id]
            let downloaded = directory.appendingPathComponent("Lists", isDirectory: true).appendingPathComponent(list.id + ".txt")
            if volatile, let source = volatileSources[list.id] {
                output.append(source)
            } else if !volatile, let sha = state?.sha256, FileManager.default.fileExists(atPath: downloaded.path) {
                output.append(Source(id: list.id, file: downloaded, text: nil, sha: sha, group: list.group))
            } else if let file = list.bundledFile, let bundle {
                output.append(Source(id: list.id, file: bundle.appendingPathComponent(file), text: nil, sha: list.bundledSHA, group: list.group))
            }
        }
        let mine = settings.myFilters.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mine.isEmpty { output.append(Source(id: "my-filters", file: nil, text: mine, sha: Self.key([mine]), group: .ads)) }
        return output
    }

    static func key(_ parts: [String]) -> String {
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        return digest.prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    private struct Plan: Sendable {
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
        let sources = sources(settings)
        let base = Self.key(["v\(ShieldFilterCompiler.version)"] + sources.map { $0.id + ":" + $0.sha + ":" + $0.group.rawValue })
        let networkKey = Self.key([base, "user"] + user.exceptions)
        let cosmeticKey = Self.key([base, "shown"] + user.shown.sorted { $0.key < $1.key }.map { $0.key + "\u{1F}" + $0.value })
        var kindKeys: [ShieldChunkKind: String] = [:]
        for kind in ShieldChunkKind.all { kindKeys[kind] = kind.isNetwork ? networkKey : cosmeticKey }
        let key = base + networkKey + cosmeticKey
        guard key != configurationKey || phase == .idle || isFailed else { return false }
        configurationKey = key
        currentSources = sources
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

    private var isFailed: Bool { if case .failed = phase { return true }; return false }

    private func identifierPrefix(_ kind: ShieldChunkKind, _ plan: Plan) -> String {
        Self.identifierPrefix + (plan.kindKeys[kind] ?? "") + "-" + kind.code + "-"
    }

    private func load(_ plan: Plan, reuseData: Bool) async {
        let available = await availableIdentifiers()
        var found: [InstalledList] = [], missing = Set<ShieldChunkKind>()
        // Reuse each kind whose lists WebKit already compiled (identifiers end in index-count).
        for kind in ShieldChunkKind.all {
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
            var rules: ShieldRuleSet?
            if !missing.isEmpty {
                let compiled = try await Self.compile(plan.sources, emit: true)
                guard !Task.isCancelled, configurationKey == plan.key else { return }
                rules = compiled
                let needsSelectors = missing.contains(.genericCosmetic) || missing.contains(.specificCosmetic)
                let invalid = needsSelectors ? await invalidSelectors(compiled.cosmeticSelectors) : []
                let user = plan.user, kinds = missing
                let emitted = try await BackgroundWork.run {
                    compiled.contentRuleChunks(invalidSelectors: invalid, userExceptions: user.exceptions, shown: user.shown, kinds: kinds)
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
                rules = try await Self.compile(plan.sources, emit: false)
                guard !Task.isCancelled, configurationKey == plan.key else { return }
            }
            if let rules, !reuseData || pageRules == nil {
                pageRules = rules.pageRules; hosts = rules.hosts; genericIndex = rules.genericIndex; statistics = rules.statistics
            }
            dataKey = plan.dataKey
            lists = found.sorted { $0.identifier < $1.identifier }
            phase = .ready
            applying = false
            onChange?()
            notifyWaiters()
            let current = Set(lists.map(\.identifier)).union(essentialIdentifier.map { [$0] } ?? [])
            for stale in available where stale.hasPrefix(Self.identifierPrefix) && !current.contains(stale) { await remove(stale) }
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

    /// Compiles one list; if WebKit refuses it, finds the refused rules by halving, drops them and
    /// compiles the rest, so one unexpected rule can never disable a whole list.
    private func compileResilient(_ identifier: String, _ rules: [String]) async throws -> WKContentRuleList {
        if let list = try? await compile(identifier, "[" + rules.joined(separator: ",") + "]") { return list }
        try Task.checkCancellation()
        var rejected = Set<Int>()
        var pending: [Range<Int>] = [rules.indices]
        let probe = identifier + "-Probe"
        while let range = pending.popLast() {
            try Task.checkCancellation()
            guard !range.isEmpty else { continue }
            if (try? await compile(probe, "[" + rules[range].joined(separator: ",") + "]")) != nil { continue }
            if range.count == 1 { rejected.insert(range.lowerBound); continue }
            let middle = range.lowerBound + range.count / 2
            pending.append(range.lowerBound..<middle)
            pending.append(middle..<range.upperBound)
        }
        await remove(probe)
        let kept = rules.indices.filter { !rejected.contains($0) }.map { rules[$0] }
        guard !kept.isEmpty else { throw FMError.invalidData }
        do {
            return try await compile(identifier, "[" + kept.joined(separator: ",") + "]")
        } catch {
            // Every rule compiles alone but not together: a WebKit that refuses page conditions (`if-top-url`)
            // beside domain conditions. Keep everything else rather than lose the list.
            let fallback = kept.filter { !$0.contains("\"if-top-url\"") }
            guard !fallback.isEmpty, fallback.count < kept.count else { throw error }
            return try await compile(identifier, "[" + fallback.joined(separator: ",") + "]")
        }
    }

    private static func compile(_ sources: [Source], emit: Bool) async throws -> ShieldRuleSet {
        try await BackgroundWork.run { try compileNow(sources, emit: emit) }
    }

    private nonisolated static func compileNow(_ sources: [Source], emit: Bool) throws -> ShieldRuleSet {
        var lists: [ShieldFilterSource] = []
        for source in sources {
            try Task.checkCancellation()
            let text: String
            if let inline = source.text { text = inline }
            else if let file = source.file { text = String(decoding: try BoundedIO.read(file, limit: 32 * 1_048_576), as: UTF8.self) }
            else { continue }
            lists.append(ShieldFilterSource(id: source.id, text: text, group: source.group))
        }
        var options = ShieldFilterCompiler.Options()
        options.emitContentRules = emit
        return ShieldFilterCompiler.compile(lists, options: options)
    }

    /// Element-hiding selectors the lists apply on `host` (site-specific, then generic ones WebKit holds),
    /// for the "Hidden on this page" inspector. Compiled on demand in the background and dropped afterwards,
    /// so nothing extra stays in memory.
    func cosmeticSelectors(for host: String) async -> (specific: [String], generic: [String]) {
        let sources = currentSources, host = host.lowercased()
        guard !sources.isEmpty else { return ([], []) }
        return (try? await BackgroundWork.run {
            let rules = try Self.compileNow(sources, emit: false)
            var specific: [String] = [], generic: [String] = [], seen = Set<String>()
            for group in rules.cosmeticGroups {
                if group.ifDomains.isEmpty {
                    guard !group.unlessDomains.contains(where: { ShieldDomain.host(host, isWithin: $0) }) else { continue }
                    for selector in group.selectors where seen.insert(selector).inserted { generic.append(selector) }
                } else if group.ifDomains.contains(where: { ShieldDomain.host(host, isWithin: $0) }) {
                    for selector in group.selectors where seen.insert(selector).inserted { specific.append(selector) }
                }
            }
            return (specific, generic)
        }) ?? ([], [])
    }

    /// Selectors WebKit's own CSS parser rejects. One bad selector would silently void the whole
    /// rule it shares, so they are dropped before compiling. Falls back to none after 20 seconds.
    private func invalidSelectors(_ selectors: [String]) async -> Set<String> {
        guard !selectors.isEmpty else { return [] }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        final class Once { var done = false }
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Set<String>, Never>) in
            Task { @MainActor in
                let result = try? await view.callAsyncJavaScript("""
                    const bad = [], doc = document.implementation.createHTMLDocument('');
                    for (let i = 0; i < list.length; i++) { try { doc.querySelector(list[i]); } catch (_) { bad.push(i); } }
                    return bad;
                    """, arguments: ["list": selectors], contentWorld: .defaultClient)
                let indexes = (result as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: Set(indexes.filter { selectors.indices.contains($0) }.map { selectors[$0] }))
            }
            Task { @MainActor in
                // A stuck web process must not hold up blocking: compile without the check.
                try? await Task.sleep(for: .seconds(20))
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: [])
            }
        }
    }

    // MARK: Essential and personal rules

    /// A small built-in list (common ad and tracker hosts) used until the full lists are ready.
    static let essentialText = """
    ||doubleclick.net^
    ||googlesyndication.com^
    ||googleadservices.com^
    ||adservice.google.com^
    ||2mdn.net^
    ||adnxs.com^
    ||amazon-adsystem.com^
    ||criteo.com^
    ||criteo.net^
    ||exoclick.com^
    ||popads.net^
    ||popcash.net^
    ||propellerads.com^
    ||adsterra.com^
    ||taboola.com^
    ||outbrain.com^
    ||pubmatic.com^
    ||rubiconproject.com^
    ||openx.net^
    ||moatads.com^
    ||adsafeprotected.com^
    ||google-analytics.com^
    ||googletagmanager.com^$third-party
    ||scorecardresearch.com^
    ||hotjar.com^
    ||quantserve.com^
    ##ins.adsbygoogle[data-ad-client]
    ##ins.adsbygoogle[data-ad-slot]
    ##div[data-google-query-id]
    """

    private func compileEssential() {
        let rules = ShieldFilterCompiler.compile([ShieldFilterSource(id: "essential", text: Self.essentialText)])
        // Small enough for one list: network and element-hiding rules together.
        let document = "[" + rules.contentRuleChunks().flatMap(\.rules).joined(separator: ",") + "]"
        let identifier = Self.identifierPrefix + "Essential-" + Self.key([document])
        essentialIdentifier = identifier
        Task { [weak self] in
            guard let self else { return }
            let list: WKContentRuleList?
            if let existing = await lookUp(identifier) { list = existing } else { list = try? await compile(identifier, document) }
            essential = list
            if lists.isEmpty { onChange?() }
            notifyWaiters()
        }
    }

    /// Compiles the person's saved blocks and hidden elements (`ShieldUserRules.personalRules`) into one
    /// small list (milliseconds). Incognito choices never reach it: they are applied from memory. Returns true
    /// when tabs must wait for the compile (`personalApplying`).
    @discardableResult
    func setPersonalRules(_ rules: [String]) -> Bool {
        let key = rules.isEmpty ? "" : Self.key(rules)
        guard key != personalKey else { return false }
        personalKey = key
        personalWork?.cancel()
        guard !rules.isEmpty else {
            personalList = nil
            personalApplying = false
            onChange?()
            return false
        }
        personalApplying = true
        let identifier = Self.userPrefix + key
        personalWork = Task { [weak self] in
            guard let self else { return }
            let list: WKContentRuleList?
            // Resilient: a rule WebKit refuses drops only that rule.
            if let existing = await lookUp(identifier) { list = existing } else { list = try? await compileResilient(identifier, rules) }
            guard !Task.isCancelled, personalKey == key else { return }
            personalList = list
            personalApplying = false
            onChange?()
            for stale in await availableIdentifiers() where stale.hasPrefix(Self.userPrefix) && stale != identifier { await remove(stale) }
        }
        return true
    }

    /// A hidden-element selector must be plain CSS that WebKit can apply natively.
    static func isHideable(_ selector: String) -> Bool { ShieldUserRules.selector(selector) == selector }

    // MARK: Updates

    struct UpdateResult: Sendable {
        var states: [String: ShieldListState] = [:]
        var failures: [String] = []
    }

    /// Downloads the enabled lists that have a source URL, with their `!#include` sublists; keeps each copy
    /// only when it is valid and differs from what is already in use (one write per changed list).
    func update(_ settings: ShieldSettings) async -> UpdateResult {
        guard !updating else { return UpdateResult() }
        updating = true
        defer { updating = false }
        var result = UpdateResult()
        let folder = directory.appendingPathComponent("Lists", isDirectory: true)
        let client = BoundedHTTPClient(cookies: [])
        defer { client.close() }
        for list in lists(settings) where settings.isEnabled(list) {
            guard let url = list.url, HTTPPolicy.allowed(url) else { continue }
            do {
                let (text, version) = try await Self.download(url, client: client)
                let encoded = Data(text.utf8)
                let sha = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
                let current = volatile ? (volatileSources[list.id]?.sha ?? list.bundledSHA) : (settings.lists[list.id]?.sha256 ?? list.bundledSHA)
                var state = settings.lists[list.id] ?? ShieldListState()
                if sha != current {
                    if volatile { volatileSources[list.id] = Source(id: list.id, file: nil, text: text, sha: sha, group: list.group) }
                    else {
                        try await BackgroundWork.run {
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try encoded.write(to: folder.appendingPathComponent(list.id + ".txt"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        }
                    }
                    state.sha256 = sha; state.version = version; state.bytes = encoded.count
                }
                state.updated = Date()
                result.states[list.id] = state
            } catch {
                result.failures.append(list.title)
            }
        }
        return result
    }

    /// One list with its sublists inlined (same server, same folder; a sublist that fails is left out, as
    /// uBlock Origin does). The result matches what the bundling script produces.
    private static func download(_ url: URL, client: BoundedHTTPClient) async throws -> (String, String) {
        let (data, response) = try await client.fetch(URLRequest(url: url), maximum: 16 * 1_048_576)
        guard response.statusCode == 200 else { throw FMError.unsupported("The server returned HTTP \(response.statusCode).") }
        var (text, version) = try validate(data)
        let names = ShieldListIncludes.names(in: text)
        guard !names.isEmpty else { return (text, version) }
        var included: [String: String] = [:], budget = 24 * 1_048_576 - text.utf8.count
        for name in names where budget > 0 {
            guard let sublist = URL(string: name, relativeTo: url)?.absoluteURL, sublist.host == url.host, HTTPPolicy.allowed(sublist),
                  let (part, reply) = try? await client.fetch(URLRequest(url: sublist), maximum: min(budget, 16 * 1_048_576)), reply.statusCode == 200 else { continue }
            let body = String(decoding: part, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            guard !body.prefix(512).lowercased().contains("<html") else { continue }
            budget -= part.count
            included[name] = body
        }
        text = ShieldListIncludes.inline(text) { included[$0] }
        return (text, version)
    }

    /// Checks a downloaded list: UTF-8 text with enough filter lines (or sublists), not a web page.
    nonisolated static func validate(_ data: Data) throws -> (String, String) {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        let start = text.prefix(512).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !start.hasPrefix("<!doctype"), !start.hasPrefix("<html") else { throw FMError.unsupported("That address returned a web page, not a filter list.") }
        var rules = 0, includes = 0, version = ""
        for line in text.split(separator: "\n", maxSplits: 400_000, omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("!") {
                if version.isEmpty, let colon = trimmed.firstIndex(of: ":"),
                   ["! version", "! last modified", "!last modified", "! updated"].contains(where: { trimmed.lowercased().hasPrefix($0) }) {
                    version = String(trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces).prefix(60))
                }
                if trimmed.hasPrefix("!#include ") { includes += 1 }
                continue
            }
            if !trimmed.isEmpty, !trimmed.hasPrefix("[") { rules += 1 }
        }
        guard rules >= 20 || includes > 0 else { throw FMError.unsupported("That address does not contain a filter list.") }
        return (text, version.isEmpty ? Date().formatted(date: .abbreviated, time: .omitted) : version)
    }

    /// Downloads and checks a list from a URL the person entered. Returns its entry and state.
    func addCustomList(_ url: URL) async throws -> (ShieldCustomList, ShieldListState) {
        guard HTTPPolicy.allowed(url) else { throw FMError.unsupported("Enter an HTTP or HTTPS address.") }
        let client = BoundedHTTPClient(cookies: [])
        defer { client.close() }
        let (text, version) = try await Self.download(url, client: client)
        var title = url.host ?? "Custom list"
        for line in text.split(separator: "\n").prefix(60) where line.lowercased().hasPrefix("! title:") {
            title = String(line.dropFirst(8).trimmingCharacters(in: .whitespaces).prefix(60)); break
        }
        let list = ShieldCustomList(id: "custom-" + UUID().uuidString.prefix(8).lowercased(), title: title, url: url)
        let encoded = Data(text.utf8)
        let sha = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        if volatile { volatileSources[list.id] = Source(id: list.id, file: nil, text: text, sha: sha, group: .ads) }
        else {
            let folder = directory.appendingPathComponent("Lists", isDirectory: true)
            try await BackgroundWork.run {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try encoded.write(to: folder.appendingPathComponent(list.id + ".txt"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
        let state = ShieldListState(enabled: true, updated: Date(), version: version, sha256: sha, bytes: encoded.count)
        return (list, state)
    }

    /// Deletes a downloaded copy (custom list removed, or a bundled list reset to its snapshot).
    func discardDownload(_ id: String) {
        if volatile { volatileSources[id] = nil; return }
        guard (try? PathPolicy.filename(id + ".txt")) != nil else { return }
        let file = directory.appendingPathComponent("Lists", isDirectory: true).appendingPathComponent(id + ".txt")
        try? FileManager.default.removeItem(at: file)
    }

    /// What "My Filters" text compiles to, without touching WebKit (for the editor).
    nonisolated static func check(myFilters text: String) -> ShieldStatistics {
        var options = ShieldFilterCompiler.Options()
        options.emitContentRules = false
        return ShieldFilterCompiler.compile([ShieldFilterSource(id: "my-filters", text: text)], options: options).statistics
    }

    // MARK: WebKit store

    private func availableIdentifiers() async -> [String] {
        if volatile { return Array(volatileRules.keys) }
        guard let store else { return [] }
        return await withCheckedContinuation { continuation in
            store.getAvailableContentRuleListIdentifiers { continuation.resume(returning: $0 ?? []) }
        }
    }

    private func lookUp(_ identifier: String) async -> WKContentRuleList? {
        if volatile { return volatileRules[identifier] }
        guard let store else { return nil }
        return await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in continuation.resume(returning: list) }
        }
    }

    private func compile(_ identifier: String, _ document: String) async throws -> WKContentRuleList {
        guard let store else { throw FMError.unsupported("WebKit content blocking is unavailable.") }
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: document) { list, error in
                if let list { continuation.resume(returning: list) }
                else { continuation.resume(throwing: error ?? FMError.invalidData) }
            }
        }
        if volatile {
            // WebKit has already mapped the compiled rules. Only that live object is reused.
            await removeFromDisk(identifier, store: store)
            try Task.checkCancellation()
            volatileRules[identifier] = list
        }
        return list
    }

    private func remove(_ identifier: String) async {
        if volatile { volatileRules[identifier] = nil; return }
        guard let store else { return }
        await removeFromDisk(identifier, store: store)
    }

    private func removeFromDisk(_ identifier: String, store: WKContentRuleListStore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.removeContentRuleList(forIdentifier: identifier) { _ in continuation.resume() }
        }
    }
}
