import SwiftUI
import WebKit
import NaturalLanguage
import Translation

/// Translates pages in place with Apple's on-device translation: each piece of text is replaced where it
/// stands, so the layout, links and forms stay the page's own. Text the page adds later (more results,
/// the next pages joined while scrolling) is translated as it comes. A tab stays translated as it moves
/// on within the page's language until Show Original.
enum PageTranslationScript {
    @MainActor static let world = WKContentWorld.world(name: "BrowserTranslation")

    static let source = #"""
    (() => {
      if (globalThis.fmTranslate) return;
      const skip = 'script, style, noscript, template, code, pre, kbd, samp, var, textarea, input, select, option, svg, math, [translate="no"], .notranslate, [contenteditable=""], [contenteditable="true"]';
      const letters = /\p{L}/u;
      let entries = new Map(), seen = new WeakSet(), next = 1, observer, timer;
      const roots = new Set();
      function collect(root, limit = 6000) {
        const found = [];
        if (!root) return found;
        const accept = node => {
          if (seen.has(node)) return false;
          const text = node.nodeValue;
          if (!text || text.trim().length < 2 || !letters.test(text)) return false;
          const parent = node.parentElement;
          return !!parent && !parent.closest(skip);
        };
        const take = node => {
          seen.add(node);
          const id = next++;
          entries.set(id, {node, original: node.nodeValue});
          found.push([id, node.nodeValue.trim().slice(0, 4000)]);
        };
        if (root.nodeType === Node.TEXT_NODE) { if (accept(root)) take(root); return found; }
        if (root.nodeType !== Node.ELEMENT_NODE && root.nodeType !== Node.DOCUMENT_NODE) return found;
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {acceptNode: node => accept(node) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT});
        for (let node; found.length < limit && (node = walker.nextNode());) take(node);
        return found;
      }
      function flush() {
        timer = undefined;
        const found = [];
        for (const root of roots) if (root.isConnected) found.push(...collect(root, 2000 - found.length));
        roots.clear();
        if (found.length) globalThis.webkit?.messageHandlers.translation?.postMessage(found);
      }
      globalThis.fmTranslate = {
        sample: () => ({text: (document.body?.innerText || document.body?.textContent || '').slice(0, 3000), lang: document.documentElement.lang || ''}),
        start() {
          const found = collect(document.body);
          observer ??= new MutationObserver(records => {
            for (const record of records) for (const node of record.addedNodes) roots.add(node);
            if (roots.size && timer === undefined) timer = setTimeout(flush, 350);
          });
          observer.observe(document.body, {childList: true, subtree: true});
          return found;
        },
        apply(pairs) {
          for (const [id, text] of pairs) {
            const entry = entries.get(id);
            if (!entry || !entry.node.isConnected || typeof text !== 'string') continue;
            const lead = entry.original.match(/^\s*/)[0], tail = entry.original.match(/\s*$/)[0];
            entry.node.nodeValue = lead + text + tail;
          }
        },
        restore() {
          observer?.disconnect(); observer = undefined;
          clearTimeout(timer); timer = undefined; roots.clear();
          for (const entry of entries.values()) if (entry.node.isConnected) entry.node.nodeValue = entry.original;
          entries = new Map(); seen = new WeakSet();
        },
      };
    })();
    """#
}

/// The translation work of the whole browser: batches of a page's text waiting for the session of their
/// language pair. A SwiftUI `translationTask` hands out sessions (and asks to download languages).
@MainActor final class PageTranslator: ObservableObject {
    struct Pair: Equatable { let source: Locale.Language; let target: Locale.Language }
    struct Batch { let tab: UUID; let pair: Pair; let items: [(Int, String)] }

    @Published private(set) var configuration: TranslationSession.Configuration?
    /// Tabs being translated, with their pair (kept across pages of the tab).
    @Published private(set) var tabs: [UUID: Pair] = [:]
    private var queue: [Batch] = []
    private var running = false
    var apply: (UUID, [[Any]]) -> Void = { _, _ in }
    var failed: (UUID, String) -> Void = { _, _ in }

    func translating(_ tab: UUID) -> Bool { tabs[tab] != nil }

    func begin(_ tab: UUID, pair: Pair) { tabs[tab] = pair }

    func stop(_ tab: UUID) {
        tabs[tab] = nil
        queue.removeAll { $0.tab == tab }
    }

    /// A new page in the tab: what was waiting belonged to the old one.
    func pageChanged(_ tab: UUID) { queue.removeAll { $0.tab == tab } }

    /// Text of a page to translate, in batches small enough to come back quickly.
    func enqueue(_ tab: UUID, items: [(Int, String)]) {
        guard let pair = tabs[tab], !items.isEmpty else { return }
        var batch: [(Int, String)] = [], size = 0
        for item in items {
            batch.append(item); size += item.1.count
            if batch.count >= 48 || size >= 6_000 { queue.append(Batch(tab: tab, pair: pair, items: batch)); batch = []; size = 0 }
        }
        if !batch.isEmpty { queue.append(Batch(tab: tab, pair: pair, items: batch)) }
        startIfNeeded()
    }

    private func startIfNeeded() {
        guard !running, let first = queue.first else { return }
        if let configuration, configuration.source == first.pair.source, configuration.target == first.pair.target {
            self.configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: first.pair.source, target: first.pair.target)
        }
    }

    /// The session belongs to one `run` alone and is used one batch at a time, never at once.
    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    private nonisolated static func translate(_ session: Unchecked<TranslationSession>, _ requests: Unchecked<[TranslationSession.Request]>) async throws -> [TranslationSession.Response] {
        try await session.value.translations(from: requests.value)
    }

    /// Runs while the session lives: every batch of its pair, visible tabs' text first as it was queued.
    func run(_ session: TranslationSession) async {
        guard let configuration else { return }
        running = true
        defer { running = false; startIfNeeded() }
        while let index = queue.firstIndex(where: { $0.pair.source == configuration.source && $0.pair.target == configuration.target }) {
            let batch = queue.remove(at: index)
            guard tabs[batch.tab] == batch.pair else { continue }
            let requests = batch.items.map { TranslationSession.Request(sourceText: $0.1, clientIdentifier: String($0.0)) }
            do {
                let responses = try await Self.translate(Unchecked(value: session), Unchecked(value: requests))
                guard tabs[batch.tab] == batch.pair else { continue }
                let pairs: [[Any]] = responses.compactMap { response in response.clientIdentifier.flatMap(Int.init).map { [$0, response.targetText] } }
                apply(batch.tab, pairs)
            } catch is CancellationError {
                return
            } catch {
                // The person declined the download, or the pair is not available: stop this tab.
                let tab = batch.tab
                stop(tab)
                failed(tab, error.localizedDescription)
            }
        }
    }
}

extension BrowserModel {
    /// Translates the tab's page into the person's language, or shows the original again.
    func toggleTranslation(_ tab: UUID) {
        if translator.translating(tab) { showOriginal(tab) } else { Task { await translate(tab) } }
    }

    func showOriginal(_ tab: UUID) {
        translator.stop(tab)
        views[tab]?.callAsyncJavaScript("globalThis.fmTranslate?.restore()", arguments: [:], in: nil, in: PageTranslationScript.world, completionHandler: nil)
    }

    /// Finds the page's language and the person's, then starts translating what the page shows.
    func translate(_ tab: UUID, pair known: PageTranslator.Pair? = nil) async {
        guard let view = views[tab], pageURL(tab) != nil else { return }
        let script = PageTranslationScript.source
        guard let sample = try? await view.callAsyncJavaScript(script + "\nreturn globalThis.fmTranslate.sample()", arguments: [:], in: nil, contentWorld: PageTranslationScript.world) as? [String: Any],
              views[tab] === view else { return }
        let pair: PageTranslator.Pair
        if let known { pair = known } else {
            guard let found = await Self.translationPair(text: sample["text"] as? String ?? "", declared: sample["lang"] as? String ?? "") else {
                showBanner(tab, BrowserBanner(title: "This page is already in your language.", symbol: "translate")); return
            }
            pair = found
        }
        let status = await LanguageAvailability().status(from: pair.source, to: pair.target)
        guard status != .unsupported else {
            showBanner(tab, BrowserBanner(title: "This page’s language can’t be translated on this iPad.", symbol: "translate")); return
        }
        connectTranslator()
        translator.begin(tab, pair: pair)
        guard let found = try? await view.callAsyncJavaScript("return globalThis.fmTranslate.start()", arguments: [:], in: nil, contentWorld: PageTranslationScript.world) as? [[Any]],
              views[tab] === view, translator.translating(tab) else { return }
        translator.enqueue(tab, items: Self.items(found))
    }

    /// Text the page added while translated.
    func receiveTranslation(_ message: WKScriptMessage, tab: UUID) {
        guard message.frameInfo.isMainFrame, translator.translating(tab), let found = message.body as? [[Any]] else { return }
        translator.enqueue(tab, items: Self.items(found))
    }

    /// A translated tab opened another page: it is translated as well once it has loaded.
    func translationPageFinished(_ tab: UUID) {
        guard let pair = translator.tabs[tab] else { return }
        translator.pageChanged(tab)
        Task { await translate(tab, pair: pair) }
    }

    func connectTranslator() {
        translator.apply = { [weak self] tab, pairs in
            self?.views[tab]?.callAsyncJavaScript("globalThis.fmTranslate?.apply(pairs)", arguments: ["pairs": pairs], in: nil, in: PageTranslationScript.world, completionHandler: nil)
        }
        translator.failed = { [weak self] tab, reason in
            self?.showBanner(tab, BrowserBanner(title: "Translation stopped: " + reason, symbol: "translate"))
        }
    }

    private static func items(_ found: [[Any]]) -> [(Int, String)] {
        found.compactMap { pair in
            guard pair.count == 2, let id = (pair[0] as? NSNumber)?.intValue, let text = pair[1] as? String else { return nil }
            return (id, text)
        }
    }

    /// The page's language (recognized from its text, else declared) and the first of the person's
    /// languages that differs from it (so a page in the first one goes to the second); nil when there is none.
    static func translationPair(text: String, declared: String) async -> PageTranslator.Pair? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let code = recognizer.dominantLanguage?.rawValue ?? String(declared.prefix(while: { $0 != "-" && $0 != "_" })).lowercased()
        guard !code.isEmpty, code != "und" else { return nil }
        let source = Locale.Language(identifier: code)
        let mine = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
        if let target = mine.first(where: { $0.languageCode != source.languageCode }) { return PageTranslator.Pair(source: source, target: target) }
        return source.languageCode == .english ? nil : PageTranslator.Pair(source: source, target: Locale.Language(identifier: "en"))
    }
}

/// Hosts the browser's translation sessions; invisible.
struct PageTranslationHost: View {
    @ObservedObject var translator: PageTranslator

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .translationTask(translator.configuration) { session in await translator.run(session) }
            .accessibilityHidden(true)
    }
}
