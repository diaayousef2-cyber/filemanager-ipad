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
      const skip = 'script,style,noscript,template,code,pre,kbd,samp,var,textarea,input,select,option,svg,math,[translate="no"],.notranslate,[contenteditable]:not([contenteditable="false"])';
      const documentID = globalThis.crypto?.randomUUID?.() || (Date.now().toString(36) + Math.random().toString(36));
      const roots = new Set(), outstanding = new Map(), applied = new Set();
      let nodes = new WeakMap(), ticket, next = 0, observer, timer, walker, activeRoot, remaining;
      function queue(root) {
        if (!root?.isConnected) return;
        if (roots.size > 256) { roots.clear(); roots.add(document.body); } else roots.add(root);
      }
      function schedule() {
        if (ticket && !timer && (roots.size || walker || remaining)) timer = setTimeout(() => {
          timer = undefined;
          const items = pump();
          if (items.length) globalThis.webkit?.messageHandlers.translation?.postMessage({ticket, items});
        }, 60);
      }
      // Streaming cursor: a document can have far more than 6,000 nodes. One bounded batch
      // crosses the JS bridge at a time, and the native response releases more work.
      function nextNode() {
        while (true) {
          if (walker) {
            const node = activeRoot.isConnected ? walker.nextNode() : null;
            if (node) return node;
            walker = activeRoot = undefined;
          }
          const [root] = roots;
          if (!root) return;
          roots.delete(root);
          if (!root.isConnected) continue;
          if (root.nodeType === 3) return root;
          if (root.nodeType !== 1 && root.nodeType !== 9) continue;
          activeRoot = root;
          walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        }
      }
      function group(node) {
        const original = node.nodeValue, old = nodes.get(node);
        if (!original || old && (old.original === original || old.written === original) ||
            !node.parentElement || node.parentElement.closest(skip) || !/\p{L}/u.test(original) || original.trim().length < 2) return;
        const g = {node: new WeakRef(node), original, at: 0, pieces: [], wait: 0, written: undefined};
        nodes.set(node,g);
        return g;
      }
      function piece(g, items) {
        let end = Math.min(g.at + 3000, g.original.length);
        if (end < g.original.length) {
          // Do not cut a surrogate pair. Prefer whole words, and preserve all original separators.
          if (/^[\uDC00-\uDFFF]$/.test(g.original[end])) end--;
          const edge = Math.max(g.at, end - 400);
          for (let i = end - 1; i >= edge; i--) if (/\s/u.test(g.original[i])) { end = i + 1; break; }
        }
        const raw = g.original.slice(g.at,end); g.at = end;
        const body = raw.trim(), part = {text: raw};
        g.pieces.push(part);
        if (body && /\p{L}/u.test(body)) {
          const id = ++next;
          g.wait++;
          outstanding.set(id, {g, part, lead: raw.slice(0, raw.length - raw.trimStart().length), tail: raw.slice(raw.trimEnd().length)});
          items.push([id,body]);
        }
      }
      function pump() {
        const items = [];
        let work = 0, size = 0;
        while (outstanding.size < 128 && items.length < 48 && size < 24000 && work++ < 1000) {
          if (!remaining) {
            const node = nextNode();
            if (!node) break;
            remaining = group(node);
            if (!remaining) continue;
          }
          const g = remaining, before = items.length;
          piece(g,items);
          if (items.length !== before) size += items[items.length - 1][1].length;
          if (g.at >= g.original.length) { remaining = undefined; finish(g); }
        }
        if (outstanding.size < 128) schedule();
        return items;
      }
      function finish(g) {
        if (g.wait || g.at < g.original.length || g.written !== undefined) return;
        const node = g.node.deref();
        if (!node?.isConnected || nodes.get(node) !== g || node.nodeValue !== g.original) return;
        g.written = g.pieces.map(p => p.text).join('');
        g.pieces = [];
        if (g.written !== g.original) { applied.add(new WeakRef(g)); node.nodeValue = g.written; }
      }
      function restore(owner) {
        if (!ticket || ticket !== owner) return;
        ticket = undefined; observer?.disconnect(); observer = undefined;
        clearTimeout(timer); timer = walker = activeRoot = remaining = undefined; roots.clear(); outstanding.clear();
        // The page may have edited a translated node. Never erase that subsequent site update.
        for (const ref of applied) {
          const g = ref.deref(), node = g?.node.deref();
          if (node?.isConnected && nodes.get(node) === g && node.nodeValue === g.written) node.nodeValue = g.original;
        }
        applied.clear(); nodes = new WeakMap();
      }
      // Reading body.innerText lays out and copies the *whole* page before slicing. Language detection
      // needs only a short sample. Never include form inputs, editors, scripts, or explicitly hidden text.
      function sample(includeText = true) {
        const parts = [], body = document.body;
        let left = 3000;
        if (includeText && body) {
          const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
          const excluded = skip + ',[hidden],[aria-hidden="true"]';
          for (let visited = 0, n; visited < 512 && left > 0 && (n = walker.nextNode()); visited++) {
            if (!n.parentElement || n.parentElement.closest(excluded)) continue;
            const text = n.nodeValue?.slice(0,left).trim();
            if (text) { parts.push(text); left -= text.length + 1; }
          }
        }
        return {documentID, text: parts.join(' '), lang: document.documentElement.lang || ''};
      }
      globalThis.fmTranslate = {
        sample,
        start(doc,owner) {
          if (doc !== documentID || !owner || !document.body) return [];
          restore(ticket); ticket = owner; queue(document.body);
          observer = new MutationObserver(records => {
            let removed = false;
            for (const r of records) {
              if (r.type === 'characterData') queue(r.target);
              else { for (const node of r.addedNodes) queue(node); removed ||= !!r.removedNodes.length; }
            }
            if (removed && applied.size > 256) for (const ref of applied) {
              const g = ref.deref(); if (!g?.node.deref()?.isConnected) applied.delete(ref);
            }
            schedule();
          });
          observer.observe(document.body,{childList:true,characterData:true,subtree:true});
          return pump();
        },
        apply(owner,pairs) {
          if (!ticket || ticket !== owner) return;
          for (const [id,text] of pairs) {
            const slot = outstanding.get(id);
            if (!slot || typeof text !== 'string') continue;
            outstanding.delete(id); slot.part.text = slot.lead + text + slot.tail;
            slot.g.wait--; finish(slot.g);
          }
          schedule();
        },
        restore,
      };
    })();
    """#
}

/// The translation work of the whole browser: batches of a page's text waiting for the session of their
/// language pair. A SwiftUI `translationTask` hands out sessions (and asks to download languages).
@MainActor final class PageTranslator: ObservableObject {
    struct Pair: Equatable { let source: Locale.Language; let target: Locale.Language }
    struct Batch { let tab: UUID; let ticket: UUID; let pair: Pair; let items: [(Int, String)] }

    @Published private(set) var configuration: TranslationSession.Configuration?
    /// Tabs being translated, with their pair (kept across pages of the tab).
    @Published private(set) var tabs: [UUID: Pair] = [:]
    private var queue: [Batch] = []
    private(set) var tickets: [UUID: UUID] = [:]
    private var running = false
    var apply: (UUID, UUID, [[Any]]) -> Void = { _, _, _ in }
    var failed: (UUID, UUID, String) -> Void = { _, _, _ in }

    func translating(_ tab: UUID) -> Bool { tabs[tab] != nil || tickets[tab] != nil }

    func prepare(_ tab: UUID) -> UUID {
        pageChanged(tab)
        let ticket = UUID(); tickets[tab] = ticket
        return ticket
    }

    func begin(_ tab: UUID, pair: Pair) { tabs[tab] = pair }

    func stop(_ tab: UUID) {
        tabs[tab] = nil
        pageChanged(tab)
    }

    /// A new page in the tab: what was waiting belonged to the old one.
    func pageChanged(_ tab: UUID) { tickets[tab] = nil; queue.removeAll { $0.tab == tab } }

    /// Text of a page to translate, in batches small enough to come back quickly.
    func enqueue(_ tab: UUID, items: [(Int, String)]) {
        guard let pair = tabs[tab], let ticket = tickets[tab], !items.isEmpty else { return }
        var batch: [(Int, String)] = [], size = 0
        for item in items {
            batch.append(item); size += item.1.count
            if batch.count >= 48 || size >= 6_000 { queue.append(Batch(tab: tab, ticket: ticket, pair: pair, items: batch)); batch = []; size = 0 }
        }
        if !batch.isEmpty { queue.append(Batch(tab: tab, ticket: ticket, pair: pair, items: batch)) }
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

    /// The system provider adapts Apple's responses; the same serial state machine is testable
    /// without prompting for an on-device language download.
    func run(_ session: TranslationSession) async {
        await process { items in
            let requests = items.map { TranslationSession.Request(sourceText: $0.1, clientIdentifier: String($0.0)) }
            let responses = try await Self.translate(Unchecked(value: session), Unchecked(value: requests))
            var values: [Int: String] = [:]
            for response in responses {
                if let key = response.clientIdentifier.flatMap(Int.init) { values[key] = response.targetText }
            }
            return values
        }
    }

    /// Runs while the session lives, one batch at a time. A late response or error never
    /// applies to a replacement page, even if its text IDs begin at one again.
    func process(_ perform: ([(Int, String)]) async throws -> [Int: String]) async {
        guard !running, let configuration else { return }
        running = true
        defer { running = false; startIfNeeded() }
        while let index = queue.firstIndex(where: { $0.pair.source == configuration.source && $0.pair.target == configuration.target }) {
            let batch = queue.remove(at: index)
            guard tabs[batch.tab] == batch.pair, tickets[batch.tab] == batch.ticket else { continue }
            do {
                let values = try await perform(batch.items)
                guard tabs[batch.tab] == batch.pair, tickets[batch.tab] == batch.ticket else { continue }
                // A missing provider response must release its JS slot too. Keep that piece original.
                let pairs: [[Any]] = batch.items.map { id, source in [id, values[id] ?? source] }
                apply(batch.tab, batch.ticket, pairs)
            } catch is CancellationError {
                if Task.isCancelled, tickets[batch.tab] == batch.ticket { queue.insert(batch, at: 0) }
                else if tickets[batch.tab] == batch.ticket {
                    stop(batch.tab); failed(batch.tab, batch.ticket, "Cancelled")
                }
                return
            } catch {
                guard tickets[batch.tab] == batch.ticket else { continue }
                stop(batch.tab)
                failed(batch.tab, batch.ticket, error.localizedDescription)
            }
        }
    }
}

extension BrowserModel {
    /// Translates the tab's page into the person's language, or shows the original again.
    func toggleTranslation(_ tab: UUID) {
        if translator.translating(tab) { showOriginal(tab) } else { requestTranslation(tab) }
    }

    private func restoreTranslation(_ tab: UUID, owner: UUID) {
        views[tab]?.callAsyncJavaScript("globalThis.fmTranslate?.restore(owner)", arguments: ["owner": owner.uuidString], in: nil, in: PageTranslationScript.world, completionHandler: nil)
    }

    func showOriginal(_ tab: UUID) {
        if let owner = translator.tickets[tab] { restoreTranslation(tab, owner: owner) }
        translator.stop(tab)
    }

    /// Reserve synchronously, not when a queued Task eventually starts. Show Original or a
    /// second load can then cancel this exact request before language detection even begins.
    private func requestTranslation(_ tab: UUID, pair: PageTranslator.Pair? = nil) {
        guard browsingAvailable, let view = views[tab], let url = pageURL(tab) else { return }
        if let owner = translator.tickets[tab] { restoreTranslation(tab, owner: owner) }
        let ticket = translator.prepare(tab), generation = documentGeneration[tab, default: 0]
        Task { [weak self, weak view] in
            guard let self, let view else { return }
            await self.translate(tab, pair: pair, ticket: ticket, generation: generation, view: view, url: url)
        }
    }

    private func translate(_ tab: UUID, pair known: PageTranslator.Pair?, ticket: UUID, generation: UInt64, view: WKWebView, url: URL) async {
        func current() -> Bool { browsingAvailable && views[tab] === view && pageURL(tab) == url &&
            documentGeneration[tab, default: 0] == generation && translator.tickets[tab] == ticket }
        guard current() else { return }
        var started = false
        defer { if !started && translator.tickets[tab] == ticket { showOriginal(tab) } }
        let script = PageTranslationScript.source
        guard let sample = try? await view.callAsyncJavaScript(script + "\nreturn globalThis.fmTranslate.sample(needText)", arguments: ["needText": known == nil], in: nil, contentWorld: PageTranslationScript.world) as? [String: Any],
              let documentID = sample["documentID"] as? String, current() else { return }
        let pair: PageTranslator.Pair
        if let known { pair = known } else {
            guard let found = await Self.translationPair(text: sample["text"] as? String ?? "", declared: sample["lang"] as? String ?? "") else {
                guard current() else { return }
                showBanner(tab, BrowserBanner(title: "This page is already in your language.", symbol: "translate")); return
            }
            pair = found
        }
        let status = await LanguageAvailability().status(from: pair.source, to: pair.target)
        guard current() else { return }
        guard status != .unsupported else {
            showBanner(tab, BrowserBanner(title: "This page’s language can’t be translated on this iPad.", symbol: "translate")); return
        }
        connectTranslator()
        translator.begin(tab, pair: pair)
        guard let found = try? await view.callAsyncJavaScript("return globalThis.fmTranslate?.start(doc, owner)", arguments: ["doc": documentID, "owner": ticket.uuidString], in: nil, contentWorld: PageTranslationScript.world) as? [[Any]],
              current() else { return }
        started = true
        translator.enqueue(tab, items: Self.items(found))
    }

    /// Text the page added while translated.
    func receiveTranslation(_ message: WKScriptMessage, tab: UUID) {
        guard browsingAvailable, message.frameInfo.isMainFrame, let view = views[tab], message.webView === view,
              let packet = message.body as? [String: Any], let owner = packet["ticket"] as? String,
              translator.tickets[tab]?.uuidString == owner, let found = packet["items"] as? [[Any]] else { return }
        translator.enqueue(tab, items: Self.items(found))
    }

    /// A translated tab opened another page: it is translated as well once it has loaded.
    func translationPageFinished(_ tab: UUID) {
        // The same document at another address (a site that changes pages by itself) is being translated already.
        guard let pair = translator.tabs[tab], translator.tickets[tab] == nil else { return }
        requestTranslation(tab, pair: pair)
    }

    func connectTranslator() {
        translator.apply = { [weak self] tab, owner, pairs in
            guard let self, self.browsingAvailable else { return }
            self.views[tab]?.callAsyncJavaScript("globalThis.fmTranslate?.apply(owner,pairs)", arguments: ["owner": owner.uuidString, "pairs": pairs], in: nil, in: PageTranslationScript.world, completionHandler: nil)
        }
        translator.failed = { [weak self] tab, owner, reason in
            guard let self, self.browsingAvailable else { return }
            self.restoreTranslation(tab, owner: owner)
            self.showBanner(tab, BrowserBanner(title: "Translation stopped: " + reason, symbol: "translate"))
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
