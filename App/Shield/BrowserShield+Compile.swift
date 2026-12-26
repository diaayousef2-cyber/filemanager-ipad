import CryptoKit
import Foundation
import WebKit
import FileManagerCore

extension BrowserShield {
    // MARK: Compiling

    /// Compiles one list; if WebKit refuses it, finds the refused rules by halving, drops them and
    /// compiles the rest, so one unexpected rule can never disable a whole list.
    func compileResilient(_ identifier: String, _ rules: [String]) async throws -> WKContentRuleList {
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

    struct UnreadableLists: Error { let sources: [Source] }
    nonisolated static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func compile(_ sources: [Source], emit: Bool) async throws -> ShieldRuleSet {
        try await BackgroundWork.run { try compileNow(sources, emit: emit) }
    }

    /// `tolerant`: a list that cannot be read is left out instead of reported.
    nonisolated static func compileNow(_ sources: [Source], emit: Bool, tolerant: Bool = false) throws -> ShieldRuleSet {
        var lists: [ShieldFilterSource] = [], unreadable: [Source] = []
        for source in sources {
            try Task.checkCancellation()
            let text: String
            if let inline = source.text { text = inline }
            else if let file = source.file {
                guard let data = try? BoundedIO.read(file, limit: 32 * 1_048_576), !source.downloaded || fingerprint(data) == source.sha else { unreadable.append(source); continue }
                text = String(decoding: data, as: UTF8.self)
            }
            else { continue }
            lists.append(ShieldFilterSource(id: source.id, text: text, group: source.group, trusted: source.trusted))
        }
        guard unreadable.isEmpty || tolerant else { throw UnreadableLists(sources: unreadable) }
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
            let rules = try Self.compileNow(sources, emit: false, tolerant: true)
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
    func invalidSelectors(_ selectors: [String]) async -> Set<String> {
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

    func compileEssential() {
        let rules = ShieldFilterCompiler.compile([ShieldFilterSource(id: "essential", text: Self.essentialText)])
        // Small enough for one list: network and element-hiding rules together.
        let document = "[" + rules.contentRuleChunks().flatMap(\.rules).joined(separator: ",") + "]"
        let identifier = Self.identifierPrefix + "Essential-" + Self.key([document])
        essentialIdentifier = identifier
        Task { [weak self] in
            guard let self else { return }
            let list: WKContentRuleList?
            if let existing = await lookUp(identifier) { list = existing } else { list = try? await compile(identifier, document) }
            guard !closed else { return }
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
        guard !closed else { return false }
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

    // MARK: WebKit store

    func availableIdentifiers() async -> [String] {
        if volatile { return Array(volatileRules.keys) }
        guard let store else { return [] }
        return await withCheckedContinuation { continuation in
            store.getAvailableContentRuleListIdentifiers { continuation.resume(returning: $0 ?? []) }
        }
    }

    func lookUp(_ identifier: String) async -> WKContentRuleList? {
        if volatile { return volatileRules[identifier] }
        guard let store else { return nil }
        return await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in continuation.resume(returning: list) }
        }
    }

    func compile(_ identifier: String, _ document: String) async throws -> WKContentRuleList {
        guard !closed else { throw CancellationError() }
        guard let store else { throw FMError.unsupported("WebKit content blocking is unavailable.") }
        defer { if closed, volatile { try? FileManager.default.removeItem(at: directory) } }
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: document) { list, error in
                if let list { continuation.resume(returning: list) }
                else { continuation.resume(throwing: error ?? FMError.invalidData) }
            }
        }
        if volatile {
            // WebKit has already mapped the compiled rules. Only that live object is reused.
            await removeFromDisk(identifier, store: store)
            guard !closed else { throw CancellationError() }
            try Task.checkCancellation()
            volatileRules[identifier] = list
        }
        return list
    }

    func remove(_ identifier: String) async {
        if volatile { volatileRules[identifier] = nil; return }
        guard let store else { return }
        await removeFromDisk(identifier, store: store)
    }

    func removeFromDisk(_ identifier: String, store: WKContentRuleListStore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.removeContentRuleList(forIdentifier: identifier) { _ in continuation.resume() }
        }
    }
}
